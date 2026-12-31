// SPDX-License-Identifier: GPL-3.0-or-later
//
// File events in the watched folders, from FSEvents: one stream for every folder, file-level
// events, delivered on a serial queue and handed to the main actor as paths. Only files that
// were created, renamed into place or written count; removals do not. With `rootChanged`, a
// watched folder that is created, renamed or deleted is reported too.

import CoreServices
import Foundation

/// Sendable by hand: its owner sets and clears `stream` on the main actor; streams are made on
/// `maker`; FSEvents calls back on `queue`.
final class FolderWatcher: @unchecked Sendable {
    /// New files, and those of them renamed into place (written elsewhere first, so whole).
    typealias Handler = @Sendable (_ files: [URL], _ renamed: Set<URL>) -> Void

    private var stream: FSEventStreamRef?
    private let queue = DispatchQueue(label: "dev.esclop.folder-watcher")
    private static let queueKey = DispatchSpecificKey<Bool>()
    /// Where streams are made. Watching a root opens the folder and its parents, and macOS holds
    /// that open for as long as it asks the person about Desktop, Documents or Downloads: on the
    /// main thread, L'Esclop froze until the question was answered.
    private let maker = DispatchQueue(label: "dev.esclop.folder-watcher.maker")
    /// Counts `start` and `stop`: a stream made for an earlier `start` is dropped.
    private var generation = 0
    /// The event id the last `start` reports from.
    @MainActor private(set) var since = FSEventStreamEventId(kFSEventStreamEventIdSinceNow)
    private let handler: Handler
    /// Report every change, removals included (the pipelines folder), not only new files.
    private let everyChange: Bool
    /// What tells files in subfolders apart. Set in `start`, while no stream runs.
    private var subfolders = Subfolders(of: [])
    /// A watched folder itself appeared, moved or went away (FSEvents' root change).
    private let rootChanged: (@Sendable () -> Void)?

    init(everyChange: Bool = false, rootChanged: (@Sendable () -> Void)? = nil, handler: @escaping Handler) {
        self.rootChanged = rootChanged
        self.everyChange = everyChange
        self.handler = handler
        queue.setSpecific(key: Self.queueKey, value: true)
    }

    deinit { stop() }

    /// Watches `folders`, replacing any earlier stream, and tells `started` on the main actor
    /// whether FSEvents took them: false for a path too long, for one, and then nothing is
    /// watched. A folder that is not there yet can be in the list: its creation is a root change.
    /// The stream reports from this call on, so what lands while it is being made is not missed.
    /// A start that a later start or `stop` replaces never calls `started`.
    /// The folders come with symlinks resolved (`WatchPlan.canonical`): FSEvents names a file by
    /// its real folder, and unless `everyChange` is on, files in its subfolders are dropped.
    /// `since` reports from an earlier start's `since` instead, for a start that replaces it.
    // ponytail: streams are made one at a time, so a start waits behind one macOS is still asking
    // about, and it reports from its own call: files that landed between the two are missed.
    // Carry the older event id, but not across a pause, if that is ever seen.
    @MainActor
    func start(_ folders: [URL], since earlier: FSEventStreamEventId? = nil, started: @escaping @MainActor @Sendable (Bool) -> Void = { _ in }) {
        stop()
        guard !folders.isEmpty else { return started(false) }
        let request = generation
        let since = earlier ?? FSEventsGetCurrentEventId()
        self.since = since
        let paths = folders.map(\.path)
        subfolders = Subfolders(of: paths)
        maker.async { [self] in
            let made = Made(stream: make(paths, since: since))
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self.install(made.stream, for: request, started: started) }
            }
        }
    }

    /// An FSEvents stream, carried from `maker` to the main actor before anyone else sees it.
    private struct Made: @unchecked Sendable {
        let stream: FSEventStreamRef?
    }

    private func make(_ paths: [String], since: FSEventStreamEventId) -> FSEventStreamRef? {
        var context = FSEventStreamContext(
            version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil, copyDescription: nil
        )
        var flags = kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer | kFSEventStreamCreateFlagUseCFTypes
        if rootChanged != nil { flags |= kFSEventStreamCreateFlagWatchRoot }
        // A screenshot is a temporary file and then a rename, so its event always waits this long.
        // A watcher of every change reloads a list for each callback: fewer of those.
        return FSEventStreamCreate(nil, Self.callback, &context, paths as CFArray, since, everyChange ? 0.3 : 0.05, UInt32(flags))
    }

    @MainActor
    private func install(_ stream: FSEventStreamRef?, for request: Int, started: @MainActor (Bool) -> Void) {
        guard request == generation else {
            // A later start or a stop came first: never scheduled, so released only.
            if let stream { FSEventStreamRelease(stream) }
            return
        }
        guard let stream else { return started(false) }
        FSEventStreamSetDispatchQueue(stream, queue)
        guard FSEventStreamStart(stream) else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            return started(false)
        }
        self.stream = stream
        started(true)
    }

    func stop() {
        generation += 1
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        self.stream = nil
        // Let a callback already running finish before this object can go away (the stream holds
        // an unretained pointer to it). Skipped when stopping from that callback itself.
        if DispatchQueue.getSpecific(key: Self.queueKey) != true { queue.sync {} }
    }

    /// Tells, by path alone, the files that are surely in a subfolder of a watched folder.
    /// FSEvents reports whole trees and `WatchPlan` skips those files: a build or an unzip brings
    /// thousands, so they go before anything reads the disk. Dropping a file takes two proofs: its
    /// folder is below a watched one, and has no watched folder's name. Anything else, an
    /// unknown spelling included, is for `WatchPlan` to decide: a wrong drop would lose a file.
    struct Subfolders {
        private let prefixes: [String]
        private let names: Set<String>

        init(of folders: [String]) {
            let folders = folders.map { folder in
                var folder = Self.plain(folder)[...]
                while folder.utf8.last == UInt8(ascii: "/") { folder = folder.dropLast() }
                return folder
            }
            prefixes = folders.map { $0 + "/" }
            // A path that is not in its plain form proves nothing.
            names = Set(folders.map(Self.name)).union(["", ".", ".."])
        }

        func contain(_ file: String) -> Bool {
            let file = Self.plain(file)
            guard let slash = file.utf8.lastIndex(of: UInt8(ascii: "/")) else { return false }
            let folder = file[..<slash]
            return prefixes.contains(where: folder.hasPrefix) && !names.contains(Self.name(folder))
        }

        /// FSEvents says /private/tmp where `WatchPlan.canonical` says /tmp.
        private static func plain(_ path: String) -> String {
            path.hasPrefix("/private/") ? String(path.dropFirst("/private".count)) : path
        }

        /// The last component. Case and Unicode form do not matter, as on most Mac disks.
        private static func name(_ folder: Substring) -> String {
            let start = folder.utf8.lastIndex(of: UInt8(ascii: "/")).map(folder.utf8.index(after:)) ?? folder.startIndex
            return folder[start...].folding(options: .caseInsensitive, locale: nil)
        }
    }

    /// Created, renamed into place or written; a file, not removed.
    static func isNewFile(_ flags: FSEventStreamEventFlags) -> Bool {
        let flags = Int(flags)
        guard flags & kFSEventStreamEventFlagItemIsFile != 0, flags & kFSEventStreamEventFlagItemRemoved == 0 else { return false }
        return flags & (kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemRenamed | kFSEventStreamEventFlagItemModified) != 0
    }

    /// Renamed and not written under this name: how macOS saves a screenshot (a temporary name,
    /// then a rename) and how an atomic write lands.
    static func isRenamedIntoPlace(_ flags: FSEventStreamEventFlags) -> Bool {
        let flags = Int(flags)
        return flags & kFSEventStreamEventFlagItemRenamed != 0 && flags & kFSEventStreamEventFlagItemModified == 0
    }

    private static let callback: FSEventStreamCallback = { _, info, count, paths, flags, _ in
        guard let info else { return }
        let watcher = Unmanaged<FolderWatcher>.fromOpaque(info).takeUnretainedValue()
        let list = unsafeBitCast(paths, to: NSArray.self) as? [String] ?? []
        // The replay from `start`'s event id ends with a history-done event: not a change.
        let changes = (0 ..< min(count, list.count)).filter { Int(flags[$0]) & kFSEventStreamEventFlagHistoryDone == 0 }
        guard !changes.isEmpty else { return }
        if let rootChanged = watcher.rootChanged, changes.contains(where: { Int(flags[$0]) & kFSEventStreamEventFlagRootChanged != 0 }) {
            rootChanged()
        }
        if watcher.everyChange {
            watcher.handler(changes.map { URL(fileURLWithPath: list[$0]) }, [])
            return
        }
        var files: [URL] = []
        var renamed = Set<URL>()
        for index in changes where isNewFile(flags[index]) && !watcher.subfolders.contain(list[index]) {
            // A rename fires for both the old and the new name; only a path that exists is new.
            guard FileManager.default.fileExists(atPath: list[index]) else { continue }
            let file = URL(fileURLWithPath: list[index])
            files.append(file)
            if isRenamedIntoPlace(flags[index]) { renamed.insert(file) }
        }
        if !files.isEmpty { watcher.handler(files, renamed) }
    }
}

/// Waits until a file stops changing: size and modification date the same over consecutive
/// checks, and the file can be opened. A screenshot arrives whole; a download or a recording
/// grows for a while, and a copy over the network can stall for most of a second and go on, so
/// a file that did not arrive whole must also go `quiet` without a change.
enum FileSettle {
    enum Outcome: Equatable {
        case steady
        /// Still, but L'Esclop may not open it: no point in waiting longer.
        case unreadable
        /// It disappeared, stayed empty, or kept changing until the timeout.
        case unsettled
    }

    struct Snapshot: Equatable {
        var size: Int
        var modified: Date
    }

    static func snapshot(_ url: URL) -> Snapshot? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else { return nil }
        return Snapshot(size: (attributes[.size] as? NSNumber)?.intValue ?? 0, modified: attributes[.modificationDate] as? Date ?? .distantPast)
    }

    /// The time a file that may still be growing must go without a change.
    static let quiet: TimeInterval = 1.5

    /// A file that arrived whole needs only the still checks: renamed into place (a screenshot),
    /// a screenshot by its folder and name, or already a second older than when it was first
    /// seen (moved or copied in with its date). Anything else may still be growing.
    static func arrivedWhole(renamed: Bool, isScreenshot: Bool, modified: Date?, firstSeen: Date) -> Bool {
        if renamed || isScreenshot { return true }
        guard let modified else { return false }
        return firstSeen.timeIntervalSince(modified) >= 1
    }

    /// A screenshot taken just now: named as one in its folder, renamed into place, and with a
    /// date of the last minute (macOS shows its thumbnail for some seconds before it saves the
    /// file). Old screenshots unpacked, copied or moved in keep their old date.
    static func isFreshScreenshot(renamed: Bool, isScreenshot: Bool, modified: Date?, firstSeen: Date) -> Bool {
        guard renamed, isScreenshot, let modified else { return false }
        return (-1 ... 60).contains(firstSeen.timeIntervalSince(modified))
    }

    /// The short check of a fresh screenshot: unchanged for 80 ms, longer than FSEvents holds
    /// back the files that came with it, and it opens and is a PNG down to its last chunk, so no
    /// writer is half way. False proves nothing: the file then takes the ordinary wait.
    static func isWholeScreenshot(_ url: URL) async -> Bool {
        let first = snapshot(url)
        try? await Task.sleep(for: .milliseconds(80))
        guard let first, let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard bytes(pngEnd.count, before: first.size, of: handle) == pngEnd else { return false }
        return snapshot(url) == first
    }

    /// A PNG's last chunk, IEND.
    private static let pngEnd = Data([0, 0, 0, 0, 0x49, 0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82])

    /// The `count` bytes that end at `size`, and never more: the file may have grown since.
    static func bytes(_ count: Int, before size: Int, of handle: FileHandle) -> Data? {
        guard size > count, (try? handle.seek(toOffset: UInt64(size - count))) != nil else { return nil }
        return try? handle.read(upToCount: count)
    }

    /// Steady once the file has been still for `steadyChecks` checks `interval` apart, its
    /// modification date is `quiet` old, and it opens. `now` and `sleep` are a clock tests replace.
    static func wait(
        for url: URL, interval: Duration = .milliseconds(300), steadyChecks: Int = 2, quiet: TimeInterval = quiet,
        timeout: Duration = .seconds(180), now: () -> Date = Date.init,
        sleep: (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    ) async -> Outcome {
        let deadline = now().addingTimeInterval(Double(timeout.components.seconds) + Double(timeout.components.attoseconds) / 1e18)
        var last = snapshot(url)
        var steady = 0
        while now() < deadline, !Task.isCancelled {
            await sleep(interval)
            guard let current = snapshot(url) else { return .unsettled }
            if current == last, current.size > 0 {
                steady += 1
                // A date in the future (another clock, on a network disk) waits for the checks alone.
                let age = now().timeIntervalSince(current.modified)
                guard steady >= steadyChecks, age >= quiet || age < -1 else { continue }
                do {
                    try FileHandle(forReadingFrom: url).close()
                    return .steady
                } catch {
                    // A writer that holds the file shut keeps it waiting; a refusal does not pass.
                    if WatchedFolders.isDenied(error) { return .unreadable }
                }
            } else {
                steady = 0
                last = current
            }
        }
        return .unsettled
    }
}
