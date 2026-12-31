// SPDX-License-Identifier: GPL-3.0-or-later
//
// Originals are copied here before anything overwrites them, so every in-place result can be
// undone. Each backup is its own folder under `Paths.backups`:
//
//   backups/<id>/<original file name>
//   backups/<id>/manifest.json      where it came from, what replaced it, when
//
// One folder per backup means the app, the CLI and the MCP server can write concurrently without
// sharing a manifest file. On APFS the copy is a clone and costs no space until the file changes.
//
// Files esclop writes carry the extended attribute `dev.esclop.optimised` so the clipboard and
// folder watchers do not optimise their own output again.

import Darwin
import Foundation

// MARK: - Backups

public struct BackupEntry: Codable, Hashable, Sendable, Identifiable {
    public var id: UUID
    /// Where the original lived.
    public var original: URL
    /// The copy inside the backup folder.
    public var backup: URL
    /// What replaced the original (differs from `original` after a format conversion).
    public var output: URL?
    public var requestID: UUID?
    public var createdAt: Date
    public var bytes: Int
    /// What the result was as it took the original's place: a restore replaces only that, and puts
    /// anything else aside. nil in backups made before 0.2.4.
    package var placed: FileVersion?
    /// The backup itself as it was made: what tells it from another file put in its place. nil in
    /// backups made before 0.2.4. Restore does not ask for it.
    package var kept: FileVersion?

    public init(id: UUID, original: URL, backup: URL, output: URL?, requestID: UUID?, createdAt: Date, bytes: Int) {
        self.id = id
        self.original = original
        self.backup = backup
        self.output = output
        self.requestID = requestID
        self.createdAt = createdAt
        self.bytes = bytes
    }

    // Older runs sometimes attached an intermediate's backup to the whole pipeline.
    // ponytail: old logs cannot distinguish a same-name, same-size intermediate.
    // New runs capture the input's backup before replacement. Drop this fallback when old logs expire.
    package func matches(_ result: OptimisationResult) -> Bool {
        original.standardizedFileURL == result.source.standardizedFileURL && backup.standardizedFileURL == result.backup?.standardizedFileURL
            && (result.bytesBefore == 0 || bytes == result.bytesBefore)
    }
}

/// What a restore set aside on the way.
public struct RestoreReport: Equatable, Sendable {
    /// Where the files set aside are now, in the Trash.
    public var trashed: [URL] = []
    /// A converted output the Trash refused; it is still at this path.
    public var leftInPlace: URL?
    /// The original was back already (another process put it back): nothing was touched.
    public var alreadyRestored = false
    /// The original as it was put back.
    package var version: FileVersion?
    /// It came from the backup as it was made, not from a file put in its place since.
    package var isKept = false
}

public struct BackupStore: Sendable {
    public static var shared: BackupStore { BackupStore(root: Paths.backups) }

    public let root: URL

    public init(root: URL) {
        self.root = root
    }

    static let manifestName = "manifest.json"

    /// Copies `original` into a new backup folder and records it.
    @discardableResult
    public func backUp(_ original: URL, requestID: UUID? = nil, output: URL? = nil) throws -> BackupEntry {
        let fm = FileManager.default
        guard fm.fileExists(atPath: original.path) else {
            throw EsclopError.fileNotFound(original.path)
        }
        let id = UUID()
        let folder = root.appendingPathComponent(id.uuidString, isDirectory: true)
        try Paths.ensure(folder)
        let copy = folder.appendingPathComponent(original.lastPathComponent)
        do {
            try fm.copyItem(at: original, to: copy)
        } catch {
            try? fm.removeItem(at: folder)
            throw EsclopError.other("Could not back up \(original.lastPathComponent): \(error.localizedDescription)")
        }
        let bytes = (try? copy.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        var entry = BackupEntry(
            id: id, original: original.standardizedFileURL, backup: copy, output: output?.standardizedFileURL,
            requestID: requestID, createdAt: Date(), bytes: bytes
        )
        entry.kept = FileVersion(copy)
        try write(entry)
        Log.backups.info("Backed up \(original.lastPathComponent, privacy: .private) as \(id.uuidString, privacy: .public)")
        return entry
    }

    /// Records what replaced the original once the result is in place.
    @discardableResult
    public func setOutput(_ output: URL, for entry: BackupEntry) throws -> BackupEntry {
        try setOutput(output, for: entry, placed: FileVersion(output))
    }

    /// The same with the version put there, which may no longer be the one at `output`.
    @discardableResult
    package func setOutput(_ output: URL, for entry: BackupEntry, placed: FileVersion?) throws -> BackupEntry {
        var updated = entry
        updated.output = output.standardizedFileURL
        updated.placed = placed
        try write(updated)
        return updated
    }

    /// When the entry's result was in place: its manifest is written last, by `setOutput`.
    /// ponytail: a file date, so a backups folder copied with new dates (a migration, a restore
    /// from Time Machine) moves it later, and an edit made before then is replaced without the
    /// Trash. Record the time in the manifest if backups are ever moved between Macs.
    public static func placedAt(_ entry: BackupEntry) -> Date? {
        FileStatus(entry.backup.deletingLastPathComponent().appendingPathComponent(manifestName))?.modified
    }

    /// Every backup, newest first. Folders without a readable manifest are skipped.
    public func entries() -> [BackupEntry] { entries(workers: 1) }

    /// The same list, its manifests read by `workers` threads for a window that waits for it.
    package func entries(workers: Int) -> [BackupEntry] {
        let folders = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        return folders.concurrentMap(workers: workers) { read(folder: $0) }.compactMap(\.self).sorted { $0.createdAt > $1.createdAt }
    }

    public func entry(id: UUID) -> BackupEntry? {
        read(folder: root.appendingPathComponent(id.uuidString, isDirectory: true))
    }

    /// The entry whose backup file is `url` (what `OptimisationResult.backup` points at).
    public func entry(forBackup url: URL) -> BackupEntry? {
        read(folder: url.deletingLastPathComponent())
    }

    /// The backup at `url` as it was made; `.never` when nobody recorded it. Compared with the file
    /// there, it says whether that still is the original.
    package func kept(at url: URL) -> FileVersion { entry(forBackup: url)?.kept ?? .never }

    package func isKept(_ backup: URL?) -> Bool { backup.map { FileVersion($0) == kept(at: $0) } ?? false }

    /// The most recent backup of the file at `original`.
    public func latest(for original: URL) -> BackupEntry? {
        let path = original.standardizedFileURL.path
        return entries().first { $0.original.path == path || $0.output?.path == path }
    }

    /// Undo and Optimise Clipboard Harder must start with the same original.
    package func validatedBackup(for result: OptimisationResult) throws -> URL {
        guard let backup = result.backup, FileManager.default.fileExists(atPath: backup.path) else {
            throw EsclopError.fileNotFound(result.backup?.path ?? result.source.path)
        }
        // A loose backup predating manifests still works.
        if let entry = entry(forBackup: backup), !entry.matches(result) {
            throw EsclopError.notPermitted("This backup belongs to a different file. Restore it from Originals.")
        }
        return backup
    }

    /// Puts a result's original back at its source path, the one restore path for the app, the
    /// CLI and the MCP server. Nothing is deleted: a file at the source path that is no longer the
    /// result's output (edited, or optimised again since) and a converted output with another name
    /// go to the Trash. The backup itself is kept until pruned.
    @discardableResult
    public func restore(_ result: OptimisationResult) throws -> RestoreReport {
        let fm = FileManager.default
        let backup = try validatedBackup(for: result)
        let original = result.source
        // Put back already, by whichever process (the CLI, an agent, another window): again would
        // send the original itself to the Trash as an edit.
        var report = RestoreReport()
        report.version = FileVersion(original)
        let isKept = isKept(backup)
        if Self.holdsOriginal(of: result) {
            report.alreadyRestored = true
            report.isKept = isKept && self.isKept(backup)
            return report
        }
        try Paths.ensure(original.deletingLastPathComponent())
        // A name of its own in the same folder (same volume): never another restore's, never a
        // file that happens to be there.
        let staging = StagedFiles.name(beside: original)
        try fm.copyItem(at: backup, to: staging)
        // Before and after, so that it holds for the whole of the copy.
        report.isKept = isKept && self.isKept(backup)
        report.version = FileVersion(staging)
        do {
            // Seen before it is judged: an edit saved right after is not replaced.
            let there = Occupant(original)
            if there.version != nil {
                let entry = entry(forBackup: backup)
                // Backups made before 0.2.4 name an output and no version. One that names neither was
                // never finished, so nobody knows whose file this is: it goes to the Trash.
                let isOurs = (entry?.placed ?? result.placed).map { $0 == there.version } ?? (entry?.output != nil && Self.holdsOutput(of: result))
                if isOurs {
                    try there.replace(with: staging)
                } else {
                    do {
                        report.trashed.append(try trash(original))
                    } catch {
                        throw EsclopError.other(Self.untrashableEdit)
                    }
                    try fm.moveToFree(staging, to: original)
                }
            } else {
                try fm.moveToFree(staging, to: original)
            }
        } catch {
            try? fm.removeItem(at: staging)
            throw error
        }
        OptimisedMark.clear(original)
        RestoredMark.set(original)
        // Check after replacement. Another spelling of the path can now name the restored file.
        let output = result.output
        if output.standardizedFileURL != original.standardizedFileURL,
           let restored = FileIdentity(original), let other = FileIdentity(output), other != restored {
            do { report.trashed.append(try trash(output)) } catch { report.leftInPlace = output }
        }
        Log.backups.info("Restored \(original.lastPathComponent, privacy: .private)")
        return report
    }

    /// One sentence for people, translated by the app (no file name: the card names it).
    public static let untrashableEdit = "The file changed after it was optimised and could not go to the Trash, so it was left as it is."

    /// For a backup that does not know the version put in place (before 0.2.4): whether the file at
    /// the source path is still the output `result` wrote: same file, same size, and not modified
    /// after the result finished.
    // ponytail: size and date, no hash; an edit that keeps the exact size and backdates the file
    // passes. Store a hash in the result if that ever matters.
    static func holdsOutput(of result: OptimisationResult) -> Bool {
        // Attributes, not URL resource values: those are cached on a URL the app keeps.
        guard let output = FileIdentity(result.output), output == FileIdentity(result.source),
              let attributes = try? FileManager.default.attributesOfItem(atPath: result.source.path),
              (attributes[.size] as? NSNumber)?.intValue == result.bytesAfter,
              let modified = attributes[.modificationDate] as? Date
        else { return false }
        // Results read back from the shared log carry whole seconds.
        return modified <= result.finishedAt.addingTimeInterval(2)
    }

    /// Whether the file at the source path is the original again: the backup, byte for byte.
    /// Reads both files when their sizes agree; call it off the main actor.
    public static func holdsOriginal(of result: OptimisationResult) -> Bool {
        guard let backup = result.backup else { return false }
        let fm = FileManager.default
        func size(_ url: URL) -> Int? { (try? fm.attributesOfItem(atPath: url.path))?[.size] as? Int }
        guard let bytes = size(result.source), bytes == size(backup) else { return false }
        return fm.contentsEqual(atPath: result.source.path, andPath: backup.path)
    }

    /// Moves `url` to the Trash and returns where it went. Tests swap it for a folder of their own.
    var trash: @Sendable (URL) throws -> URL = { url in
        var resulting: NSURL?
        try FileManager.default.trashItem(at: url, resultingItemURL: &resulting)
        return (resulting as URL?) ?? url
    }

    public func delete(_ entry: BackupEntry) throws {
        try FileManager.default.removeItem(at: entry.backup.deletingLastPathComponent())
    }

    /// Removes backups older than `days` (0 keeps everything). Returns how many were removed.
    @discardableResult
    public func prune(olderThan days: Int, now: Date = Date()) -> Int {
        guard days > 0 else { return 0 }
        let cutoff = now.addingTimeInterval(-Double(days) * 86400)
        var removed = 0
        for entry in entries() where entry.createdAt < cutoff {
            if (try? delete(entry)) != nil { removed += 1 }
        }
        return removed
    }

    /// Total bytes held by backups.
    public func totalBytes() -> Int {
        entries().reduce(0) { $0 + $1.bytes }
    }

    private func write(_ entry: BackupEntry) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(entry)
        let folder = entry.backup.deletingLastPathComponent()
        try data.write(to: folder.appendingPathComponent(Self.manifestName), options: .atomic)
    }

    private func read(folder: URL) -> BackupEntry? {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent(Self.manifestName)) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(BackupEntry.self, from: data)
    }
}

// MARK: - Reading many files

/// The size and date `attributesOfItem` gives (a link's own, not its target's) from one `lstat`:
/// that call also reads every extended attribute and the owner's name, 25 times the cost.
package struct FileStatus: Equatable, Sendable {
    package let size: Int
    package let modified: Date

    package init?(_ url: URL) {
        var info = stat()
        var path = [CChar](repeating: 0, count: Int(PATH_MAX))
        // The spelling Foundation passes to the disk, for volumes that tell é from e + ´.
        guard (url.path as NSString).getFileSystemRepresentation(&path, maxLength: path.count), lstat(path, &info) == 0 else { return nil }
        size = Int(info.st_size)
        modified = Date(timeIntervalSinceReferenceDate: Double(info.st_mtimespec.tv_sec) - Date.timeIntervalBetween1970AndReferenceDate + Double(info.st_mtimespec.tv_nsec) / 1e9)
    }
}

package extension Array where Element: Sendable {
    /// `map` on at most `workers` threads, in the array's order. Blocks until all are done.
    func concurrentMap<T: Sendable>(workers: Int, _ transform: @Sendable (Element) -> T) -> [T] {
        let workers = Swift.min(workers, count)
        guard workers > 1 else { return map(transform) }
        let lock = NSLock()
        nonisolated(unsafe) var parts = [[T]](repeating: [], count: workers)
        DispatchQueue.concurrentPerform(iterations: workers) { worker in
            let part = stride(from: worker, to: count, by: workers).map { transform(self[$0]) }
            lock.withLock { parts[worker] = part }
        }
        return indices.map { parts[$0 % workers][$0 / workers] }
    }
}

// MARK: - Extended attributes

public enum Xattr {
    public static func get(_ name: String, at url: URL) -> Data? {
        url.withUnsafeFileSystemRepresentation { path -> Data? in
            guard let path else { return nil }
            let length = getxattr(path, name, nil, 0, 0, 0)
            guard length >= 0 else { return nil }
            var data = Data(count: length)
            let read = data.withUnsafeMutableBytes { getxattr(path, name, $0.baseAddress, length, 0, 0) }
            return read >= 0 ? data.prefix(read) : nil
        }
    }

    public static func set(_ name: String, _ data: Data, at url: URL) throws {
        let status = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return data.withUnsafeBytes { setxattr(path, name, $0.baseAddress, data.count, 0, 0) }
        }
        guard status == 0 else {
            throw EsclopError.other("Could not set \(name) on \(url.lastPathComponent): \(String(cString: strerror(errno)))")
        }
    }

    public static func remove(_ name: String, at url: URL) {
        url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return }
            removexattr(path, name, 0)
        }
    }

    public static func names(at url: URL) -> [String] {
        url.withUnsafeFileSystemRepresentation { path -> [String] in
            guard let path else { return [] }
            let length = listxattr(path, nil, 0, 0)
            guard length > 0 else { return [] }
            var buffer = [CChar](repeating: 0, count: length)
            let read = listxattr(path, &buffer, length, 0)
            guard read > 0 else { return [] }
            return buffer[0 ..< read].split(separator: 0).map { String(decoding: $0.map { UInt8(bitPattern: $0) }, as: UTF8.self) }
        }
    }
}

/// The marker on files esclop wrote. The value is a small JSON note: when and which version.
public enum OptimisedMark {
    public static let name = "dev.esclop.optimised"

    public static func set(_ url: URL, note: String = "1") throws {
        try Xattr.set(name, Data(note.utf8), at: url)
    }

    public static func isMarked(_ url: URL) -> Bool {
        Xattr.get(name, at: url) != nil
    }

    public static func value(_ url: URL) -> String? {
        Xattr.get(name, at: url).map { String(decoding: $0, as: UTF8.self) }
    }

    public static func clear(_ url: URL) {
        Xattr.remove(name, at: url)
    }
}

/// The marker a restore leaves, so a watched folder does not optimise the original it put back
/// (the optimised mark is gone). The value is the file's modification date then: once the file
/// changes, the mark no longer holds.
/// ponytail: the mark travels with a copy that keeps the date (Finder's), so that copy is skipped
/// in another watched folder until edited; also compare the inode if that is ever seen.
public enum RestoredMark {
    public static let name = "dev.esclop.restored"

    static func set(_ url: URL) {
        guard let modified = modified(url) else { return }
        try? Xattr.set(name, Data(String(modified).utf8), at: url)
    }

    /// Restored, and not changed since.
    public static func holds(_ url: URL) -> Bool {
        guard let data = Xattr.get(name, at: url), let marked = Double(String(decoding: data, as: UTF8.self)) else { return false }
        return modified(url) == marked
    }

    private static func modified(_ url: URL) -> Double? {
        ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date)?.timeIntervalSinceReferenceDate
    }
}
