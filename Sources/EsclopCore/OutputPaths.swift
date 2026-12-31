// SPDX-License-Identifier: GPL-3.0-or-later
//
// Turns an `OutputLocation` into a file URL. Shared by the engines, the CLI (to preview where
// things land) and pipelines, so a template means the same thing everywhere.
//
// Templates: `%f` the source name without extension, `%e` the output extension, `%d` the
// source's folder, a leading `~` the home folder. A template ending in `/`, or naming an existing
// folder, receives `<name>.<extension>`; a template without an extension gets one. Relative
// templates are relative to the source's folder.

import CoreFoundation
import CoreGraphics
import Foundation
import UniformTypeIdentifiers

package struct FileIdentity: Hashable, Codable, Sendable {
    let volume: dev_t
    let inode: ino_t

    package init?(_ url: URL) {
        var info = stat()
        guard stat(url.path, &info) == 0 else { return nil }
        volume = info.st_dev
        inode = info.st_ino
    }

    package func isOnVolume(of other: FileIdentity) -> Bool { volume == other.volume }
}

package extension FileManager {
    /// Moves a file to a name that must be free, and stays free of any other file until the move:
    /// `moveItem` looks first and then renames, which replaces what appeared in between.
    /// It still does the moves the system cannot make this way: to another volume, or on a file
    /// system that does not know them.
    func moveToFree(_ file: URL, to target: URL) throws {
        if renamex_np(file.path, target.path, UInt32(RENAME_EXCL)) == 0 { return }
        if errno == EEXIST { throw CocoaError(.fileWriteFileExists, userInfo: [NSFilePathErrorKey: target.path]) }
        try moveItem(at: file, to: target)
    }
}

/// Which content a file held at one moment: the same file, size and modification date. Extended
/// attributes do not count, so a Finder tag or L'Esclop's own mark is no change.
// ponytail: no hash; an edit that keeps the size and puts the exact date back passes.
package struct FileVersion: Hashable, Codable, Sendable {
    private let inode: ino_t
    private let size: off_t
    private let seconds: Int
    private let nanoseconds: Int

    package init?(_ url: URL) {
        var info = stat()
        guard stat(url.path, &info) == 0 else { return nil }
        // Some servers number their files anew each time they are asked.
        var volume = statfs()
        let isLocal = statfs(url.path, &volume) == 0 && volume.f_flags & UInt32(MNT_LOCAL) != 0
        inode = isLocal ? info.st_ino : 0
        size = info.st_size
        seconds = info.st_mtimespec.tv_sec
        nanoseconds = info.st_mtimespec.tv_nsec
    }

    private init() { (inode, size, seconds, nanoseconds) = (0, -1, 0, 0) }

    /// A version no file has.
    package static let never = FileVersion()

    /// The file someone asks for now. One that is not there gets a version no file has: whatever
    /// appears at its path later is not what they asked for.
    package static func asked(_ url: URL) -> FileVersion { FileVersion(url) ?? never }

    /// Whether this can be the file `result` was made from: its size, and no later than the start of
    /// the run (results read back from the log carry whole seconds).
    package func canBeOriginal(of result: OptimisationResult) -> Bool {
        size == result.bytesBefore && Double(seconds) <= result.startedAt.timeIntervalSince1970 + 1
    }

    /// Asked right before a result replaces `url`: throws `changedMeanwhile` when the file is no
    /// longer the version the result was made from.
    package func checkStillThere(_ url: URL) throws {
        guard let now = FileVersion(url) else { throw EsclopError.fileNotFound(url.path) }
        if now != self { throw EsclopError.changedMeanwhile }
    }
}

/// Whether two paths name one file by one name: written with another case or accent, or through a
/// linked folder. A hard link or a symbolic link of its own is another name.
package func isSameName(_ one: URL, _ other: URL) -> Bool {
    if one.standardizedFileURL.path == other.standardizedFileURL.path { return true }
    func canonical(_ url: URL) -> String? {
        var info = stat()
        // New URLs: one that is kept remembers what it was once told.
        let url = URL(fileURLWithPath: url.path)
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT != S_IFLNK else { return nil }
        return (try? url.resourceValues(forKeys: [.canonicalPathKey]))?.canonicalPath
    }
    guard let first = canonical(one) else { return false }
    return first == canonical(other)
}

/// What is at a path that a result is about to take. Made before the backup of it, so that the
/// swap replaces the version the backup holds, and nothing that came later.
package struct Occupant: Sendable {
    package let url: URL
    /// Nil when nothing is there: then a file that appears meanwhile is not replaced either.
    package let version: FileVersion?

    /// `known`: the only version that may be replaced, when an earlier one than today's counts.
    package init(_ url: URL, known: FileVersion? = nil) {
        self.url = url
        version = FileVersion(url).map { known ?? $0 }
    }

    /// Moves `staged` (beside `url`) into place and returns its version there: the swap keeps the
    /// file, its size and its date.
    @discardableResult
    package func replace(with staged: URL) throws -> FileVersion? {
        let fm = FileManager.default
        let placed = FileVersion(staged)
        if let version, fm.fileExists(atPath: url.path) {
            try version.checkStillThere(url)
            // Someone can save between that look and the swap: the file it displaced is looked at
            // too before it goes.
            // ponytail: on APFS the swap is one step. Elsewhere the system makes it in two, and a save
            // between them goes (2 of 22,574 forced on HFS+): move the file aside first if that shows.
            let aside = StagedFiles.name(beside: url)
            _ = try fm.replaceItemAt(url, withItemAt: staged, backupItemName: aside.lastPathComponent, options: .withoutDeletingBackupItem)
            if let displaced = FileVersion(aside), displaced != version {
                Self.putBack(aside, at: url, over: placed)
                throw EsclopError.changedMeanwhile
            }
            try? fm.removeItem(at: aside)
        } else {
            try fm.moveToFree(staged, to: url)
        }
        return placed
    }

    /// The file at `aside` was at `url` until a swap put `placed` there: it goes back, unless a
    /// newer one was saved over `placed` meanwhile. That one stays, as if saved over both.
    private static func putBack(_ aside: URL, at url: URL, over placed: FileVersion?) {
        var last = placed, next = FileVersion(aside)
        while renamex_np(aside.path, url.path, UInt32(RENAME_SWAP)) == 0 {
            let out = FileVersion(aside)
            // What came out is what was put there last: nobody saved in between.
            if out == last { return (try? FileManager.default.removeItem(at: aside)) ?? () }
            (last, next) = (next, out)
        }
        // Not every file system swaps.
        withdraw(placed, at: url)
        giveBack(aside, to: url)
    }

    /// Under its own name, or beside it when another file has that by now.
    private static func giveBack(_ aside: URL, to url: URL) {
        let fm = FileManager.default
        do { try fm.moveToFree(aside, to: url) } catch { try? fm.moveToFree(aside, to: OutputLocation.unique(url)) }
    }

    /// Deletes the file at `url` when it is `version`, and throws when another one is there, also
    /// one saved at the last moment: the file leaves its name first, and is looked at again.
    package static func remove(_ version: FileVersion, at url: URL) throws {
        let fm = FileManager.default
        try version.checkStillThere(url)
        let aside = StagedFiles.name(beside: url)
        try fm.moveToFree(url, to: aside)
        do {
            try version.checkStillThere(aside)
            try fm.removeItem(at: aside)
        } catch {
            giveBack(aside, to: url)
            throw error
        }
    }

    /// Takes back a file L'Esclop put at `url`, unless another one is there by now.
    package static func withdraw(_ placed: FileVersion?, at url: URL) {
        if let placed { try? remove(placed, at: url) }
    }
}

/// A pipeline's input file, and the files the run made. Any step may write to their paths; none may
/// replace a version there that the run neither read nor wrote. The runner and the engine share one, which the engine updates as it
/// writes: a look at the path afterwards could take someone else's version for the run's own.
package final class PipelineInput: @unchecked Sendable, Codable {
    package let url: URL
    private let lock = NSLock()
    private var version: FileVersion?
    private var lastPlaced: FileVersion?
    /// The other files the run made, each as it left it.
    private var made: [(url: URL, version: FileVersion)] = []

    /// `version`: the one the run is for, when whoever asked has seen it; else the one there now.
    package init(_ url: URL, version: FileVersion? = nil) {
        self.url = url.standardizedFileURL
        self.version = version ?? FileVersion(url)
    }

    package convenience init(from decoder: any Decoder) throws {
        self.init(try decoder.singleValueContainer().decode(URL.self))
    }

    package func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(url)
    }

    /// Whether `other` names the input, in any spelling (`/tmp`, another case, a link).
    package func isAt(_ other: URL) -> Bool {
        if other.standardizedFileURL.path == url.path { return true }
        guard let file = FileIdentity(url) else { return false }
        return file == FileIdentity(other)
    }

    /// The input's own path when `other` is another spelling of it: what a backup made there is
    /// the original of. Any other file is its own.
    package func original(at other: URL) -> URL { isSameName(url, other) ? url : other }

    /// The version the run last read or wrote at the input's path.
    package var current: FileVersion? { lock.withLock { version } }

    /// The version a step of the run itself last put at the input's path, and so the only one
    /// Restore may replace. Never what was found there after a script: that can be someone's edit.
    package var placed: FileVersion? { lock.withLock { lastPlaced } }

    /// The only version a step may replace or delete at `destination`, the input or a file the run
    /// made; nil for any other file.
    package func known(at destination: URL) -> FileVersion? {
        if let mine = lock.withLock({ made }).last(where: { isSameName($0.url, destination) }) { return mine.version }
        return isAt(destination) ? lock.withLock { version } : nil
    }

    /// The run put `placed` at `destination`.
    package func wrote(_ placed: FileVersion?, at destination: URL) {
        guard let placed else { return }
        guard isAt(destination) else { return keep(placed, at: destination) }
        lock.withLock {
            version = placed
            lastPlaced = placed
        }
    }

    /// `version` at `destination`, not the input, counts as the run's from now on.
    package func keep(_ version: FileVersion, at destination: URL) {
        let others = lock.withLock { made }.filter { !isSameName($0.url, destination) }
        lock.withLock { made = others + [(destination, version)] }
    }

    /// After a script or a Shortcut, which may write the input: takes what is there as the run's
    /// own, and says whether it is another version.
    package func acceptCurrent() -> Bool {
        let now = FileVersion(url)
        return lock.withLock {
            defer { if now != nil { version = now } }
            return now != nil && now != version
        }
    }
}

/// All originals in one ⌥-drop, shared by its jobs. Protect both the names and the files
/// behind them, including aliases on case-insensitive volumes and hard links.
package struct ProtectedOriginals: Sendable, Codable {
    private let paths: Set<String>
    private let files: Set<FileIdentity>

    package init(_ originals: [URL]) {
        paths = Set(originals.map { $0.standardizedFileURL.path })
        files = Set(originals.compactMap(FileIdentity.init))
    }

    package func checkWrite(to url: URL) throws {
        if paths.contains(url.standardizedFileURL.path) || FileIdentity(url).map(files.contains) == true {
            throw EsclopError.notPermitted("This step would replace an original you chose to keep. Choose a different destination.")
        }
    }
}

public extension OutputLocation {
    /// Where the result of processing `source` into a file with extension `ext` goes.
    /// `.sameFolder` never overwrites an existing file; `.path` does (the person named it).
    /// `.inPlace` with a new extension takes the next free name (`IMG 2.jpg`) rather than
    /// replace an unrelated sibling.
    func destination(
        for source: URL, extension ext: String,
        sameFolderTemplate: String = "%f-optimised", temporaryRoot: URL = Paths.temporary
    ) -> URL {
        let folder = source.deletingLastPathComponent()
        let stem = source.deletingPathExtension().lastPathComponent
        switch self {
        case .inPlace:
            let candidate = folder.appendingPathComponent(stem).appendingPathExtension(ext)
            return candidate.standardizedFileURL.path == source.standardizedFileURL.path ? candidate : Self.unique(candidate)
        case .sameFolder:
            // With the default template a conversion keeps the plain name (photo.png gives
            // photo.webp): only a result in the same format needs another name.
            let converts = UTType(filenameExtension: ext.lowercased()) != UTType(filenameExtension: source.pathExtension.lowercased())
            let template = converts && sameFolderTemplate == EsclopSettings.sameFolderNameTemplate.defaultValue ? "%f" : sameFolderTemplate
            let name = Self.expand(template, stem: stem, ext: ext, folder: folder)
            var candidate = folder.appendingPathComponent(name).appendingPathExtension(ext)
            if candidate.standardizedFileURL.path == source.standardizedFileURL.path {
                candidate = folder.appendingPathComponent("\(name)-optimised").appendingPathExtension(ext)
            }
            return Self.unique(candidate)
        case .temporary:
            let unique = String(UUID().uuidString.prefix(8))
            return temporaryRoot.appendingPathComponent("results/\(unique)", isDirectory: true)
                .appendingPathComponent(stem).appendingPathExtension(ext)
        case let .path(template):
            let expanded = Self.expand(template, stem: stem, ext: ext, folder: folder)
            var url = expanded.hasPrefix("/")
                ? URL(fileURLWithPath: expanded)
                : folder.appendingPathComponent(expanded)
            var isDirectory: ObjCBool = false
            if template.hasSuffix("/") || (FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue) {
                url = url.appendingPathComponent(stem).appendingPathExtension(ext)
            } else if url.pathExtension.isEmpty {
                url = url.appendingPathExtension(ext)
            }
            return url.standardizedFileURL
        }
    }

    /// Throws when `destination`, named by a `.path` template, ends in an extension of another
    /// format than `ext` (`-o photo.jpg` for a PDF). Spellings of one type (jpg/jpeg, tif/tiff),
    /// heic/heif, m4v/mp4 and extensions macOS does not know (`photo.v2`) pass.
    static func checkExtension(of destination: URL, matches ext: String) throws {
        let given = destination.pathExtension.lowercased()
        let expected = ext.lowercased()
        guard !given.isEmpty, given != expected,
              let givenType = UTType(filenameExtension: given), !givenType.isDynamic,
              let expectedType = UTType(filenameExtension: expected)
        else { return }
        let pairs: [Set<UTType>] = [[.heic, .heif], Set([.mpeg4Movie, UTType("com.apple.m4v-video")].compactMap { $0 })]
        if givenType == expectedType || pairs.contains(where: { $0.contains(givenType) && $0.contains(expectedType) }) { return }
        throw EsclopError.invalidArgument(
            "\(destination.lastPathComponent) ends in .\(given), but the result is .\(expected): name it .\(expected) or leave the extension out"
        )
    }

    static func expand(_ template: String, stem: String, ext: String, folder: URL) -> String {
        var text = template
        if text == "~" || text.hasPrefix("~/") {
            text = FileManager.default.homeDirectoryForCurrentUser.path + text.dropFirst()
        }
        return text
            .replacingOccurrences(of: "%f", with: stem)
            .replacingOccurrences(of: "%e", with: ext)
            .replacingOccurrences(of: "%d", with: folder.path)
    }

    /// `name.ext`, else `name 2.ext`, `name 3.ext`...
    static func unique(_ url: URL) -> URL {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return url }
        let folder = url.deletingLastPathComponent()
        let stem = url.deletingPathExtension().lastPathComponent
        let ext = url.pathExtension
        for n in 2 ... 10000 {
            let candidate = folder.appendingPathComponent("\(stem) \(n)").appendingPathExtension(ext)
            if !fm.fileExists(atPath: candidate.path) { return candidate }
        }
        return folder.appendingPathComponent("\(stem) \(UUID().uuidString)").appendingPathExtension(ext)
    }
}

/// A file L'Esclop just made, and the version it put there: what is at `url` later may be
/// someone else's.
public struct MadeFile: Sendable {
    public let url: URL
    package let version: FileVersion?

    package init(url: URL, version: FileVersion?) {
        self.url = url
        self.version = version
    }

    /// Copies `file` to `copy`, whole or not at all, and never over a file that is there or that
    /// appears meanwhile. `asked`: the only version of `file` to copy.
    package static func copy(of file: URL, to copy: URL, asked: FileVersion? = nil) throws -> MadeFile {
        let fm = FileManager.default
        let staging = StagedFiles.name(beside: copy)
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: file.path, isDirectory: &isDirectory), !isDirectory.boolValue else { throw EsclopError.fileNotFound(file.path) }
        do {
            try fm.copyItem(at: file, to: staging)
            // Afterwards, so that it holds for the whole of the copy.
            try asked?.checkStillThere(file)
            let version = FileVersion(staging)
            try fm.moveToFree(staging, to: copy)
            return MadeFile(url: copy, version: version)
        } catch {
            try? fm.removeItem(at: staging)
            throw error
        }
    }

    /// Takes the file back, unless another one is there by now.
    package func withdraw() { Occupant.withdraw(version, at: url) }
}

/// Files that only count as a set, such as a PDF's pages: all of them land, or none.
public enum StagedFiles {
    /// A hidden name in the folder of `url`, free of its own: short, so that a file with the
    /// longest name there can be has one too. What a crash leaves there goes with `removeLeftovers`.
    package static func name(beside url: URL) -> URL {
        url.deletingLastPathComponent().appendingPathComponent(".esclop-\(UUID().uuidString.prefix(8))")
    }

    /// Calls `write` once per name with a path in a hidden folder inside `folder`, then moves
    /// each file to its name there, or to the next free one (`name 2.png`), so nothing that
    /// exists is replaced. A throw, or a name `write` did not fill, leaves nothing behind.
    /// The staging folder sits in `folder` so the moves stay on one volume; one a crash left
    /// there goes with `removeLeftovers`.
    public static func publish(_ names: [String], into folder: URL, write: (Int, URL) throws -> Void) throws -> [MadeFile] {
        let fm = FileManager.default
        try Paths.ensure(folder)
        removeLeftovers(in: folder)
        let staging = name(beside: folder.appendingPathComponent("pages"))
        try fm.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: staging) }
        let staged = names.map { staging.appendingPathComponent($0) }
        for (index, url) in staged.enumerated() {
            try write(index, url)
            guard fm.fileExists(atPath: url.path) else { throw EsclopError.other("Could not write \(names[index])") }
        }
        var published: [MadeFile] = []
        do {
            for url in staged {
                // A file that appears meanwhile stays too.
                let target = OutputLocation.unique(folder.appendingPathComponent(url.lastPathComponent))
                let version = FileVersion(url)
                try fm.moveToFree(url, to: target)
                published.append(MadeFile(url: target, version: version))
            }
        } catch {
            for file in published { file.withdraw() }
            throw error
        }
        return published
    }
}

public extension StagedFiles {
    /// Removes what a kill in the middle of a swap left in `folder`: the hidden files and folders
    /// L'Esclop stages beside a target (`.photo.jpg.esclop-1A2B3C4D`, `.esclop-1A2B3C4D`,
    /// `.photo.jpg.esclop-restore-1A2B3C4D`), once a day old. The engines' writes and
    /// `publish` call it first; the other stagers (restore, a pipeline's move, Save) leave theirs
    /// for the next of those in the folder.
    /// The age is the status change date: a staged file keeps its source's modification date
    /// (dates are preserved), but on APFS and HFS+ a move or a copy sets that one to now.
    // ponytail: a day old, so a swap still copying to a slow disk is never taken; lists the
    // folder on every write. Keep a list of swept folders if a huge folder makes that show.
    // A file system without a separate status change date (exFAT, FAT32, some network volumes)
    // reports the preserved date instead: there a staged old file can go in the instant
    // between its staging and its swap, if another job writes into the same folder then. Stage
    // without the preserved dates, and set them after the swap, if that is ever seen.
    static func removeLeftovers(in folder: URL, now: Date = Date()) {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: folder.path) else { return }
        // A local regex: a static one is not Sendable, which the strict concurrency check rejects.
        let leftover = #/\.(.+\.)?esclop-(restore-)?[0-9A-F]{8}/#
        for name in names where name.hasPrefix(".") && name.wholeMatch(of: leftover) != nil {
            let url = folder.appendingPathComponent(name)
            guard let changed = (try? url.resourceValues(forKeys: [.attributeModificationDateKey]))?.attributeModificationDate,
                  now.timeIntervalSince(changed) > 86400 else { continue }
            try? fm.removeItem(at: url)
        }
    }
}

public extension CropSize {
    /// "16:9" -> 1.777..., "1.5" -> 1.5. nil when absent or malformed.
    var aspectRatioValue: Double? {
        guard let text = aspectRatio?.trimmingCharacters(in: .whitespaces), !text.isEmpty else { return nil }
        let parts = text.split(whereSeparator: { $0 == ":" || $0 == "/" || $0 == "x" })
        if parts.count == 2, let w = Double(parts[0]), let h = Double(parts[1]), w > 0, h > 0 {
            return w / h
        }
        if parts.count == 1, let value = Double(parts[0]), value > 0 { return value }
        return nil
    }

    /// The pixel size this crop produces from an image of `width` x `height`: aspect ratio crops
    /// keep as much of the image as fits, `longEdge` scales the longer side, a single width or
    /// height keeps the aspect, both crop to fill.
    func targetSize(fromWidth width: Int, height: Int) -> (width: Int, height: Int) {
        if let region = region(inWidth: width, height: height) {
            let scaling = CropSize(width: self.width, height: self.height, longEdge: longEdge)
            return scaling.targetSize(fromWidth: Int(region.width), height: Int(region.height))
        }
        let w = Double(width)
        let h = Double(height)
        if let ratio = aspectRatioValue {
            var cw = w
            var ch = w / ratio
            if ch > h {
                ch = h
                cw = h * ratio
            }
            if let longEdge, longEdge > 0 {
                let scale = Double(longEdge) / max(cw, ch)
                if scale < 1 {
                    cw *= scale
                    ch *= scale
                }
            } else if let tw = self.width, tw > 0, Double(tw) < cw {
                ch = ch * Double(tw) / cw
                cw = Double(tw)
            } else if let th = self.height, th > 0, Double(th) < ch {
                cw = cw * Double(th) / ch
                ch = Double(th)
            }
            return (max(1, Int(cw.rounded())), max(1, Int(ch.rounded())))
        }
        if let longEdge, longEdge > 0 {
            let scale = min(1, Double(longEdge) / max(w, h))
            return (max(1, Int((w * scale).rounded())), max(1, Int((h * scale).rounded())))
        }
        switch (self.width, self.height) {
        case let (tw?, th?) where tw > 0 && th > 0:
            return (tw, th)
        case let (tw?, _) where tw > 0:
            return (tw, max(1, Int((h * Double(tw) / w).rounded())))
        case let (_, th?) where th > 0:
            return (max(1, Int((w * Double(th) / h).rounded())), th)
        default:
            return (width, height)
        }
    }

    /// The free crop clamped inside a `width` x `height` image; nil without one or when it
    /// leaves nothing.
    func region(inWidth width: Int, height: Int) -> CGRect? {
        guard let rect else { return nil }
        let clamped = CGRect(x: rect.x, y: rect.y, width: rect.width, height: rect.height)
            .intersection(CGRect(x: 0, y: 0, width: width, height: height))
        guard !clamped.isNull, clamped.width >= 1, clamped.height >= 1 else { return nil }
        return clamped.integral
    }

    /// Whether the result changes the aspect ratio (a real crop) rather than only scaling.
    func cropsAspect(fromWidth width: Int, height: Int) -> Bool {
        if let region = region(inWidth: width, height: height) {
            return region.size != CGSize(width: width, height: height)
        }
        let target = targetSize(fromWidth: width, height: height)
        let before = Double(width) / Double(height)
        let after = Double(target.width) / Double(target.height)
        return abs(before - after) > 0.01
    }
}
