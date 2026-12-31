// SPDX-License-Identifier: GPL-3.0-or-later
//
// What every kind engine shares: the environment (settings, tools, backups, the image engine
// client), the resolved plan for one file, the produced temporary file, and placing that file
// where the request says (backup, extended attribute, dates, "already smaller").

import EsclopCore
import Foundation
import UniformTypeIdentifiers

struct EngineEnvironment: Sendable {
    let settings: SettingsStore
    let tools: ToolLocator
    let backups: BackupStore
    let images: EngineClient
    let workRoot: URL
    /// The files of the options popover's estimates (the app only).
    var kept: KeptOutputs?
    /// This engine makes estimates: what it produces is kept.
    var keepsOutputs = false

    func value<V>(_ setting: Setting<V>) -> V { setting.value(in: settings) }
}

/// Which public entry point started the work; decides whether a larger result is acceptable.
enum Operation: String, Sendable {
    case optimise, convert, downscale, crop, fit, strip
}

/// A request resolved against the settings for one source file.
struct Plan: Sendable {
    var operation: Operation
    var request: OptimisationRequest
    /// Explicit target format (from the request or the operation).
    var format: OutputFormat?
    var downscale: Double?
    var crop: CropSize?
    var strip: Bool
    var keepHDR: Bool
    /// Applies the "convert automatically" format lists (clipboard, folders, drop zone).
    var automatic: Bool
    /// Speed changes: keep every frame (true) or keep the frame rate (false). nil follows the setting.
    var keepFrames: Bool?
    var watermark: Watermark?

    init(operation: Operation, request: OptimisationRequest, env: EngineEnvironment) {
        self.operation = operation
        self.request = request
        format = request.format
        downscale = request.downscale.flatMap { $0 > 0 && $0 < 1 ? $0 : nil }
        crop = request.crop
        let setting = env.value(EsclopSettings.stripMetadata)
        // An agent may ask for more stripping, never less: false from MCP keeps the setting.
        strip = request.origin == .mcp ? (request.stripMetadata == true || setting) : request.stripMetadata ?? setting
        keepHDR = request.keepHDR ?? env.value(EsclopSettings.keepHDR)
        automatic = [.app, .clipboard, .dropZone, .watchedFolder, .hotkey].contains(request.origin)
    }

    var isAggressive: Bool { request.quality.tier == .aggressive }

    /// Pure compression may not grow the file; a conversion or crop is the person's intent.
    func allowsLarger(formatChanged: Bool) -> Bool {
        if formatChanged || crop != nil { return true }
        return false
    }

    /// The compression factor for `kind`: custom tiers carry their own, normal and aggressive
    /// come from the settings (with the per-format "always aggressive" switches).
    func factor(for kind: MediaKind, format: OutputFormat?, env: EngineEnvironment) -> Int {
        switch request.quality.tier {
        case .custom:
            return request.quality.factor
        case .aggressive:
            return aggressiveFactor(kind, env)
        case .normal:
            let always: Bool
            switch format {
            case .jpeg?: always = env.value(EsclopSettings.useAggressiveOptimisationJPEG)
            case .png?: always = env.value(EsclopSettings.useAggressiveOptimisationPNG)
            case .gif?: always = env.value(EsclopSettings.useAggressiveOptimisationGIF)
            case .pdf?: always = env.value(EsclopSettings.useAggressiveOptimisationPDF)
            default: always = kind == .video && env.value(EsclopSettings.useAggressiveOptimisationMP4)
            }
            if always { return aggressiveFactor(kind, env) }
            switch kind {
            case .image: return env.value(EsclopSettings.imageCompression)
            case .video: return env.value(EsclopSettings.videoCompression)
            case .audio: return env.value(EsclopSettings.audioCompression)
            case .pdf: return env.value(EsclopSettings.imageCompression)
            }
        }
    }

    private func aggressiveFactor(_ kind: MediaKind, _ env: EngineEnvironment) -> Int {
        switch kind {
        case .image, .pdf: return env.value(EsclopSettings.imageAggressiveCompression)
        case .video: return env.value(EsclopSettings.videoAggressiveCompression)
        case .audio: return env.value(EsclopSettings.audioAggressiveCompression)
        }
    }
}

/// An image laid over a picture or video.
struct Watermark: Sendable {
    var image: URL
    var position: WatermarkCorner
    /// 0...1
    var opacity: Double
    /// Watermark width as a fraction of the picture's width.
    var scale: Double
}

/// A finished file in the work folder, waiting to be placed.
struct Produced: Sendable {
    var url: URL
    var width: Int?
    var height: Int?
    var duration: TimeInterval?
    var steps: [String]
    /// Format or geometry changed, so a larger file is still a valid answer.
    var allowLarger: Bool
    /// No pixel or sample changed (a lossless recompression), so any saving is worth keeping.
    var lossless = false
}

/// A scratch folder for one operation, removed when done.
struct WorkFolder: Sendable {
    let url: URL

    init(root: URL) throws {
        url = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try Paths.ensure(url)
    }

    func file(_ name: String) -> URL { url.appendingPathComponent(name) }

    func file(stem: String, ext: String) -> URL {
        url.appendingPathComponent(stem).appendingPathExtension(ext)
    }

    func remove() {
        try? FileManager.default.removeItem(at: url)
    }
}

func fileSize(_ url: URL) -> Int {
    (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.intValue ?? 0
}

func fileExists(_ url: URL) -> Bool {
    FileManager.default.fileExists(atPath: url.path)
}

/// Reports progress for one source.
struct ProgressSink: Sendable {
    let requestID: UUID
    let source: URL
    let report: @Sendable (OptimisationProgress) -> Void

    func callAsFunction(_ fraction: Double, _ message: String? = nil) {
        report(OptimisationProgress(requestID: requestID, source: source, fraction: fraction, message: message))
    }

    /// A sink mapping 0...1 onto `range` of this one, for multi-step work.
    func scaled(_ range: ClosedRange<Double>) -> ProgressSink {
        ProgressSink(requestID: requestID, source: source) { progress in
            var mapped = progress
            if progress.fraction >= 0 {
                mapped.fraction = range.lowerBound + progress.fraction * (range.upperBound - range.lowerBound)
            }
            report(mapped)
        }
    }

    static let none = ProgressSink(requestID: UUID(), source: URL(fileURLWithPath: "/")) { _ in }
}

// MARK: - Placing results

enum ResultWriter {
    /// A lossy re-encode in the same format and size replaces the original only when it saves
    /// at least this share: a smaller gain is not worth another generation of loss.
    /// ponytail: one share for every kind and size; per-format thresholds if a format needs one.
    static let minimumLossyGain = 0.03

    /// Bytes a result has to save to replace its source: one byte when lossless.
    static func minimumSaving(of bytes: Int, lossless: Bool) -> Int {
        lossless ? 1 : max(1, Int((Double(bytes) * minimumLossyGain).rounded(.up)))
    }

    /// Moves `produced` where the request says and returns the result. Backs up the original
    /// before anything overwrites it, marks the output, copies the original's dates. `read` is the
    /// version of the source the result was made from: any other version is never replaced.
    /// `published` is for tests: it runs once the result is in place.
    static func place(
        _ produced: Produced, source: URL, kind: MediaKind, request: OptimisationRequest,
        started: Date, read: FileVersion? = nil, env: EngineEnvironment, published: () throws -> Void = {}
    ) throws -> OptimisationResult {
        let fm = FileManager.default
        let bytesBefore = fileSize(source)
        let bytesAfter = fileSize(produced.url)
        guard bytesAfter > 0 else {
            throw EsclopError.other("The optimiser produced an empty file for \(source.lastPathComponent)")
        }
        if !produced.allowLarger, bytesBefore - bytesAfter < minimumSaving(of: bytesBefore, lossless: produced.lossless) {
            throw EsclopError.alreadySmaller
        }

        // Same format, same extension: photo.jpg stays photo.jpg, not photo.jpeg. A new JPEG
        // takes the usual .jpg.
        var ext = produced.url.pathExtension.isEmpty ? source.pathExtension : produced.url.pathExtension
        if let producedType = UTType(filenameExtension: ext.lowercased()),
           producedType == UTType(filenameExtension: source.pathExtension.lowercased())
        {
            ext = source.pathExtension
        } else if ext.lowercased() == "jpeg" {
            ext = "jpg"
        }
        let location = Self.location(for: request, source: source, kind: kind, extension: ext, env: env)
        let destination = location.destination(
            for: source, extension: ext,
            sameFolderTemplate: env.value(EsclopSettings.sameFolderNameTemplate),
            temporaryRoot: Paths.temporary
        )
        if case .path = location { try OutputLocation.checkExtension(of: destination, matches: ext) }
        try request.protectedOriginals?.checkWrite(to: destination)
        let sourcePath = source.standardizedFileURL.path
        let replacesSource = isSameName(destination, source)
        // A template can resolve to the source itself; that is an in-place write too.
        let inPlace = location == .inPlace || replacesSource
        if inPlace, !replacesSource { try request.protectedOriginals?.checkWrite(to: source) }
        if inPlace, request.origin == .mcp, !env.value(EsclopSettings.allowOverwriteOriginals) {
            throw EsclopError.notPermitted(EsclopError.agentOverwriteMessage)
        }

        // Seen before its backup. The source, in any spelling, counts as it was read; a pipeline's
        // input counts as the run knows it, whichever file this step works on.
        let isSource = replacesSource || FileIdentity(destination).map { $0 == FileIdentity(source) } == true
        let there = Occupant(destination, known: isSource ? read : request.pipelineInput?.known(at: destination))
        try Self.checkMayReplace(there, for: request, env: env)
        var backup: BackupEntry?
        if inPlace {
            backup = try env.backups.backUp(source, requestID: request.id)
        }
        var overwritten: BackupEntry?
        // A pipeline's input written over from a copy: its backup is the run's to return.
        let overInput = request.pipelineInput.map { isSameName($0.url, destination) } == true
        if !replacesSource, there.version != nil {
            // A file a template names is about to be overwritten: it is kept too. No backup, no
            // overwrite. (In place, a sibling with the new extension is never replaced.)
            overwritten = try env.backups.backUp(request.pipelineInput?.original(at: destination) ?? destination, requestID: request.id)
        }

        if env.value(EsclopSettings.preserveDates) {
            copyDates(from: source, to: produced.url)
        }

        // Stage next to the destination so the final swap stays on one volume.
        let folder = destination.deletingLastPathComponent()
        let staging = StagedFiles.name(beside: destination)
        let placed: FileVersion?
        do {
            try Paths.ensure(folder)
            StagedFiles.removeLeftovers(in: folder)
            try fm.moveItem(at: produced.url, to: staging)
            if inPlace, kind == .image {
                try copyFinderDetails(from: source, to: staging)
            }
            // The last thing before the swap. The source is still the version read, so the backup
            // made above holds that version too.
            if inPlace || request.sourceVersion != nil { try read?.checkStillThere(source) }
            placed = try there.replace(with: staging)
        } catch {
            try? fm.removeItem(at: staging)
            // Nothing was replaced: a backup of it would list a file never changed in Originals.
            for entry in [backup, overwritten].compactMap({ $0 }) { try? env.backups.delete(entry) }
            throw error
        }

        try published()

        // In place with a new extension: the converted file replaces the original.
        if location == .inPlace, !replacesSource, fm.fileExists(atPath: sourcePath) {
            do {
                if let read { try Occupant.remove(read, at: source) } else { try fm.removeItem(at: source) }
            } catch {
                // Only the file put there above: someone may have saved their own under that name.
                Occupant.withdraw(placed, at: destination)
                if let backup { try? env.backups.delete(backup) }
                throw error
            }
        }

        request.pipelineInput?.wrote(placed, at: destination)
        // A newer version that took its place is not optimised: without the mark it still can be.
        if placed == FileVersion(destination) { try? OptimisedMark.set(destination, note: markNote()) }
        if let entry = backup {
            // The backup is there whether or not its manifest could be written again.
            backup = (try? env.backups.setOutput(destination, for: entry, placed: placed)) ?? entry
            BackupPruner.pruneIfDue(env)
        }

        let finished = Date()
        Log.engine.info("\(source.lastPathComponent, privacy: .private): \(bytesBefore) -> \(bytesAfter) bytes in \(String(format: "%.2f", finished.timeIntervalSince(started))) s")
        var result = OptimisationResult(
            source: source, output: destination, backup: (backup ?? (overInput ? overwritten : nil))?.backup,
            kind: MediaKind.of(destination) ?? kind, bytesBefore: bytesBefore, bytesAfter: bytesAfter,
            width: produced.width, height: produced.height, duration: produced.duration,
            startedAt: started, finishedAt: finished, steps: produced.steps, requestID: request.id
        )
        result.placed = placed
        return result
    }

    /// The request's location, except for a result in another format (`ext` differs from the
    /// source's) when the location came from the settings: then "Converted … go" for `kind`. An
    /// agent that may not overwrite files keeps its own default where that setting says in place or
    /// names a folder (a template could land on a file that exists, which its policy refuses).
    static func location(for request: OptimisationRequest, source: URL, kind: MediaKind, extension ext: String, env: EngineEnvironment) -> OutputLocation {
        guard request.locationFromSettings == true, ext.lowercased() != source.pathExtension.lowercased() else { return request.location }
        let converted = env.value(EsclopSettings.convertedBehaviour(for: kind))
            .location(specificFolder: env.value(EsclopSettings.specificFolderTemplate))
        guard request.origin != .mcp || env.value(EsclopSettings.allowOverwriteOriginals) else {
            return converted == .sameFolder || converted == .temporary ? converted : request.location
        }
        return converted
    }

    /// Agents (MCP) replace a file only when the person allowed it, except those the same pipeline
    /// run works on or made: a step can name any place, whatever the request's own location is.
    static func checkMayReplace(_ there: Occupant, for request: OptimisationRequest, env: EngineEnvironment) throws {
        guard request.origin == .mcp, there.version != nil, !env.value(EsclopSettings.allowOverwriteOriginals),
              request.pipelineInput?.known(at: there.url) == nil
        else { return }
        throw EsclopError.notPermitted(EsclopError.agentOverwriteMessage)
    }

    static func markNote() -> String {
        let date = ISO8601DateFormatter().string(from: Date())
        return #"{"by":"esclop","at":"\#(date)"}"#
    }

    /// A conversion creates a new file, so Finder cannot inherit these from the destination.
    /// Apply them on the destination volume before committing the replacement. Do not copy
    /// the old type, creator, alias flags, embedded metadata or L’Esclop’s own marks.
    static func copyFinderDetails(from source: URL, to staging: URL) throws {
        for name in ["com.apple.metadata:_kMDItemUserTags", "com.apple.metadata:kMDItemFinderComment"] {
            if let value = Xattr.get(name, at: source) { try Xattr.set(name, value, at: staging) }
        }
        let name = "com.apple.FinderInfo"
        guard let info = Xattr.get(name, at: source), info.count == 32 else { return }
        var target = Xattr.get(name, at: staging) ?? Data(count: 32)
        guard target.count == 32 else { return }
        // FileInfo's two flag bytes are big-endian. Keep invisibility, stationery and name
        // lock, the Finder label and hidden extension, then the two icon coordinates.
        target[8] = (target[8] & ~0x58) | (info[8] & 0x58)
        target[9] = (target[9] & ~0x1E) | (info[9] & 0x1E)
        target[10 ..< 14] = info[10 ..< 14]
        try Xattr.set(name, target, at: staging)
    }

    static func copyDates(from source: URL, to target: URL) {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: source.path) else { return }
        var dates: [FileAttributeKey: Any] = [:]
        if let created = attributes[.creationDate] { dates[.creationDate] = created }
        if let modified = attributes[.modificationDate] { dates[.modificationDate] = modified }
        try? FileManager.default.setAttributes(dates, ofItemAtPath: target.path)
    }
}

/// Applies `backupRetentionDays` at most once an hour per process, after a new backup, and in
/// the app at launch and every hour after (`prune`).
public enum BackupPruner {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var last: [String: Date] = [:]

    static func pruneIfDue(_ env: EngineEnvironment) {
        let days = env.value(EsclopSettings.backupRetentionDays)
        guard days > 0 else { return }
        let key = env.backups.root.path
        lock.lock()
        let due = last[key].map { Date().timeIntervalSince($0) > 3600 } ?? true
        if due { last[key] = Date() }
        lock.unlock()
        guard due else { return }
        let backups = env.backups
        DispatchQueue.global(qos: .utility).async {
            let removed = backups.prune(olderThan: days)
            if removed > 0 { Log.backups.info("Pruned \(removed) backups older than \(days) days") }
        }
    }

    /// The temporary folder's own limit, in days: it goes after this long even when backups are
    /// kept for ever.
    // ponytail: a copied file's result lives there; Undo of a copy older than a week finds its
    // place gone while its backup lasts. Follow the backups' days if people undo older copies.
    public static let temporaryDays = 7

    /// The app's sweep, at launch and hourly, so old originals go even when no new in-place job
    /// runs: backups older than `days` (0 keeps them), and whatever L'Esclop left in its temporary
    /// folder (copied images, optimised copies, downloads, dropped files, work and estimate
    /// folders, a pipeline's or a Shortcut's files) not touched for `days`, or `temporaryDays`
    /// when that is shorter or backups are kept for ever. A folder that holds only folders (`clipboard`, `results`, `downloads` …)
    /// holds one per item: each goes on its own date. Anything else goes on its own. Blocks;
    /// call it off the main actor.
    public static func prune(days: Int, backups: BackupStore, temporary: URL = Paths.temporary, now: Date = Date()) {
        if days > 0 {
            let removed = backups.prune(olderThan: days, now: now)
            if removed > 0 { Log.backups.info("Pruned \(removed) backups older than \(days) days") }
        }
        let limit = days > 0 ? min(days, temporaryDays) : temporaryDays
        let cutoff = now.addingTimeInterval(-Double(limit) * 86400)
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.contentModificationDateKey, .isDirectoryKey]
        func children(_ folder: URL) -> [URL] { (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys)) ?? [] }
        func isFolder(_ url: URL) -> Bool { (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false }
        func isOld(_ url: URL) -> Bool { ((try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? now) < cutoff }
        // A folder's date moves when something is added to it or removed from it.
        for entry in children(temporary) {
            let inside = isFolder(entry) ? children(entry) : []
            if isFolder(entry), inside.allSatisfy(isFolder) {
                for item in inside where isOld(item) { try? fm.removeItem(at: item) }
            } else if isOld(entry) {
                try? fm.removeItem(at: entry)
            }
        }
    }
}

// MARK: - Formats

extension OutputFormat {
    /// The format of an existing file, from its type identifier.
    static func of(type: UTType) -> OutputFormat? {
        let table: [(UTType, OutputFormat)] = [
            (.png, .png), (.jpeg, .jpeg), (.gif, .gif), (.webP, .webp), (.heic, .heic), (.heif, .heic),
            (.tiff, .tiff), (.bmp, .bmp), (.pdf, .pdf), (.mpeg4Movie, .mp4), (.quickTimeMovie, .mov),
            (.mp3, .mp3), (.wav, .wav), (.mpeg4Audio, .m4a),
        ]
        for (candidate, format) in table where type.conforms(to: candidate) { return format }
        switch type.identifier {
        case "public.avif", "public.avis": return .avif
        case "public.jpeg-xl": return .jxl
        case "org.webmproject.webm": return .webm
        case "org.matroska.mkv": return .mkv
        case "org.xiph.flac": return .flac
        case "org.xiph.ogg-audio", "org.xiph.opus": return .opus
        case "com.apple.m4a-audio": return .m4a
        default: return nil
        }
    }

    static func of(url: URL) -> OutputFormat? {
        UTType(filenameExtension: url.pathExtension.lowercased()).flatMap { of(type: $0) }
            ?? OutputFormat(name: url.pathExtension)
    }
}
