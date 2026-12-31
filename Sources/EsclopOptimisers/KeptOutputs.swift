// SPDX-License-Identifier: GPL-3.0-or-later
//
// The options popover prices its choices by really encoding them. The files it made stay here
// while it is open, so the choice the person clicks is placed instead of encoded a second time.

import CryptoKit
import EsclopCore
import Foundation

/// Finished files of size estimates, handed to the job that would make the same file again.
/// One is found only by everything that decides its bytes (`Key`); anything else encodes as usual.
/// Sendable by hand: `entries` is behind `lock`.
public final class KeptOutputs: @unchecked Sendable {
    /// What decides the bytes an engine writes: the source's content and extension, the resolved
    /// request and every setting. Where the result goes, and under which name, is `ResultWriter`'s.
    struct Key: Equatable, Sendable {
        let content: SHA256Digest
        let ext: String
        let plan: Data
        let settings: [String: JSONValue]

        /// nil when the job is not one an estimate makes, or the source cannot be read.
        init?(_ source: URL, kind: MediaKind, plan: Plan, env: EngineEnvironment) {
            guard kind == .image || kind == .pdf, plan.operation == .optimise, plan.watermark == nil, plan.keepFrames == nil else { return nil }
            // A path that names the file can rule a format out (`adaptiveAlternative`).
            if case let .path(path) = plan.request.location, !path.hasSuffix("/"), plan.format == nil { return nil }
            var request = plan.request
            request.id = UUID(uuid: UUID_NULL)
            request.sources = []
            request.location = .inPlace
            request.locationFromSettings = nil
            request.showResultUI = false
            request.protectedOriginals = nil
            // Which version it must be is the job's to check; its content is in the key.
            request.sourceVersion = nil
            request.askedVersions = nil
            request.workingCopies = nil
            request.staysHere = nil
            request.knownVersion = nil
            request.askedPipeline = nil
            // The origin counts only through these two.
            request.origin = .app
            request.stripMetadata = plan.strip
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            guard let request = try? encoder.encode([request]), let content = try? Self.hash(source) else { return nil }
            self.content = content
            ext = source.pathExtension.lowercased()
            self.plan = request + Data([plan.automatic ? 1 : 0])
            settings = SettingsRegistry.shared.snapshot(in: env.settings)
        }

        private static func hash(_ url: URL) throws -> SHA256Digest {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            var hasher = SHA256()
            while let chunk = try autoreleasepool(invoking: { try handle.read(upToCount: 1 << 20) }), !chunk.isEmpty {
                hasher.update(data: chunk)
            }
            return hasher.finalize()
        }
    }

    private struct Entry {
        let key: Key
        let produced: Produced
        let bytes: Int
        let version: FileVersion
    }

    /// Past either limit the oldest go.
    static let maximumFiles = 16
    let maximumBytes: Int

    private let root: URL
    private let lock = NSLock()
    private var entries: [Entry] = []
    private var closed = 0

    public init(root: URL = Paths.temporary.appendingPathComponent("kept", isDirectory: true), maximumBytes: Int = 200_000_000) {
        self.root = root
        self.maximumBytes = maximumBytes
    }

    var isEmpty: Bool { lock.withLock { entries.isEmpty } }

    /// How many times the popover has closed: an estimate reads it as it starts.
    var closings: Int { lock.withLock { closed } }

    /// Keeps a copy of `produced` (a clone on APFS, so it takes no time or space of its own),
    /// unless the popover closed since `closings` was read: nothing would delete it then.
    func keep(_ produced: Produced, for key: Key, closings: Int) {
        let bytes = fileSize(produced.url)
        guard bytes > 0, bytes <= maximumBytes else { return }
        let folder = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        var kept = produced
        kept.url = folder.appendingPathComponent(produced.url.lastPathComponent)
        do {
            try Paths.ensure(folder)
            try FileManager.default.copyItem(at: produced.url, to: kept.url)
        } catch {
            try? FileManager.default.removeItem(at: folder)
            return
        }
        let version = FileVersion.asked(kept.url)
        lock.withLock {
            guard closed == closings else {
                try? FileManager.default.removeItem(at: folder)
                return
            }
            drop { $0.key == key }
            entries.append(Entry(key: key, produced: kept, bytes: bytes, version: version))
            while entries.count > Self.maximumFiles || entries.reduce(0, { $0 + $1.bytes }) > maximumBytes {
                let oldest = entries.removeFirst()
                try? FileManager.default.removeItem(at: oldest.produced.url.deletingLastPathComponent())
            }
        }
    }

    /// The kept file for `key`, copied into `work`; it stays kept for a choice made again.
    /// Only as it was made: it takes the original's place, so another file there is dropped.
    func copy(for key: Key, into work: WorkFolder) -> Produced? {
        lock.withLock {
            guard let entry = entries.last(where: { $0.key == key }) else { return nil }
            var produced = entry.produced
            let target = work.file(produced.url.lastPathComponent)
            do {
                try entry.version.checkStillThere(produced.url)
                try FileManager.default.copyItem(at: produced.url, to: target)
                // Afterwards too, so that it holds for the whole of the copy.
                try entry.version.checkStillThere(produced.url)
            } catch {
                try? FileManager.default.removeItem(at: target)
                drop { $0.key == key }
                return nil
            }
            produced.url = target
            return produced
        }
    }

    /// The popover closed.
    public func removeAll() {
        lock.withLock {
            closed += 1
            drop { _ in true }
        }
    }

    private func drop(_ matches: (Entry) -> Bool) {
        for entry in entries where matches(entry) {
            try? FileManager.default.removeItem(at: entry.produced.url.deletingLastPathComponent())
        }
        entries.removeAll(where: matches)
    }
}
