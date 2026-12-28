// SPDX-License-Identifier: GPL-3.0-or-later
//
// The Originals window's load, over several threads and with one `lstat` a check: the same list
// as reading one original at a time, never more than one load for a burst of changes, and no wait
// behind a load that hangs.

import EsclopCore
import EsclopIPC
@testable import EsclopAppKit
import Foundation
import Testing

@MainActor
@Suite(.serialized) struct OriginalsLoadTests {
    /// The load as 0.2.3 had it, word for word: what the list must still say.
    enum Reference {
        static func load(_ store: BackupStore, log: ResultsLog) -> [OriginalItem] {
            let folders = (try? FileManager.default.contentsOfDirectory(at: store.root, includingPropertiesForKeys: nil)) ?? []
            let entries = folders.compactMap { read(folder: $0) }.sorted { $0.createdAt > $1.createdAt }
            return items(entries.filter { FileManager.default.fileExists(atPath: $0.backup.path) }, log: log)
        }

        static func read(folder: URL) -> BackupEntry? {
            guard let data = try? Data(contentsOf: folder.appendingPathComponent("manifest.json")) else { return nil }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return try? decoder.decode(BackupEntry.self, from: data)
        }

        static func items(_ entries: [BackupEntry], log: ResultsLog) -> [OriginalItem] {
            let logged = Dictionary(log.recent(limit: .max).compactMap { result in result.backup.map { ($0.standardizedFileURL.path, result) } }, uniquingKeysWith: { newest, _ in newest })
            return entries.map { entry in
                if let result = logged[entry.backup.standardizedFileURL.path], entry.matches(result) {
                    return OriginalItem(entry: entry, result: result, inPlace: isInPlace(entry))
                }
                let output = entry.output ?? entry.original
                let kind = MediaKind.of(entry.original) ?? .image
                let bytesAfter = entry.output == nil ? -1 : size(of: output)
                let result = OptimisationResult(
                    id: entry.id, source: entry.original, output: output, backup: entry.backup, kind: kind,
                    bytesBefore: entry.bytes, bytesAfter: bytesAfter,
                    startedAt: entry.createdAt, finishedAt: entry.output == nil ? entry.createdAt : placedAt(entry) ?? entry.createdAt,
                    requestID: entry.requestID
                )
                return OriginalItem(entry: entry, result: result, inPlace: isInPlace(entry))
            }
        }

        static func isInPlace(_ entry: BackupEntry) -> Bool {
            let fm = FileManager.default
            guard fm.fileExists(atPath: entry.original.path), size(of: entry.original) == entry.bytes else { return false }
            guard let output = entry.output, output.standardizedFileURL != entry.original.standardizedFileURL else { return true }
            return !fm.fileExists(atPath: output.path)
        }

        static func size(of url: URL) -> Int {
            ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.intValue ?? 0
        }

        static func placedAt(_ entry: BackupEntry) -> Date? {
            let manifest = entry.backup.deletingLastPathComponent().appendingPathComponent("manifest.json")
            return (try? FileManager.default.attributesOfItem(atPath: manifest.path))?[.modificationDate] as? Date
        }
    }

    /// Every way an original can be: `make` puts its files in `folder` and returns the entry.
    enum Case: CaseIterable {
        case optimised, inPlace, edited, empty, missing, missingBackup, linkedBackup, deadBackupLink
        case link, linkOfTheSize, deadLink, folder, underAFile, unreadable
        case converted, convertedAndRestored, convertedOutputGone, sameOutputSpeltLonger, outputInOtherCase
        case letterCase, composed, decomposed, emoji, noOutput, noExtension, video, otherVolume, notAFile
        case corrupt, truncated, emptyManifest, noManifest, manifestIsAFolder, extraKeys

        func make(_ index: Int, in folder: URL, backups: URL) throws -> BackupEntry? {
            let fm = FileManager.default
            func file(_ name: String, _ bytes: Int) throws -> URL {
                let url = folder.appendingPathComponent(name)
                try Data(repeating: 7, count: bytes).write(to: url)
                return url
            }
            func link(_ name: String, to target: String) throws -> URL {
                let url = folder.appendingPathComponent(name)
                try fm.createSymbolicLink(atPath: url.path, withDestinationPath: target)
                return url
            }
            let id = UUID(), bytes = self == .empty ? 0 : 600
            let backupFolder = backups.appendingPathComponent(id.uuidString)
            try fm.createDirectory(at: backupFolder, withIntermediateDirectories: true)
            var original = folder.appendingPathComponent("Photo \(index).png")
            var output: URL?
            var backup: URL?
            switch self {
            case .optimised, .corrupt, .truncated, .emptyManifest, .noManifest, .manifestIsAFolder, .extraKeys, .missingBackup, .linkedBackup, .deadBackupLink:
                original = try file("Photo \(index).png", 300)
            case .inPlace: original = try file("Photo \(index).png", 600)
            case .edited: original = try file("Photo \(index).png", 777)
            case .empty, .missing: break
            case .link:
                _ = try file("target \(index)", 600)
                original = try link("Photo \(index).png", to: "target \(index)")
            // A link is judged by its own size, as before: 600 bytes of path.
            case .linkOfTheSize: original = try link("Photo \(index).png", to: String(repeating: "./", count: 299) + "..")
            case .deadLink: original = try link("Photo \(index).png", to: String(repeating: "./", count: 298) + "gone")
            case .folder:
                original = folder.appendingPathComponent("Folder \(index).png")
                try fm.createDirectory(at: original, withIntermediateDirectories: true)
            case .underAFile: original = try file("File \(index)", 600).appendingPathComponent("Photo.png")
            case .unreadable:
                original = try file("Photo \(index).png", 600)
                try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: original.path)
            case .converted: output = try file("Photo \(index).webp", 200)
            case .convertedAndRestored:
                original = try file("Photo \(index).png", 600)
                output = try file("Photo \(index).webp", 200)
            case .convertedOutputGone:
                original = try file("Photo \(index).png", 600)
                output = folder.appendingPathComponent("Photo \(index).webp")
            case .sameOutputSpeltLonger:
                original = try file("Photo \(index).png", 600)
                output = URL(string: folder.absoluteString + "x/../Photo%20\(index).png")
            case .outputInOtherCase:
                original = try file("Photo \(index).png", 600)
                output = folder.appendingPathComponent("PHOTO \(index).PNG")
            case .letterCase:
                _ = try file("Photo \(index).png", 600)
                original = folder.appendingPathComponent("photo \(index).PNG")
            case .composed:
                _ = try file("Cafe\u{301} \(index).png", 600)
                original = folder.appendingPathComponent("Caf\u{e9} \(index).png")
            case .decomposed:
                _ = try file("Caf\u{e9} \(index).png", 600)
                original = folder.appendingPathComponent("Cafe\u{301} \(index).png")
            case .emoji: original = try file("📷 한국어 \(index).png", 600)
            case .noOutput: original = try file("Photo \(index).png", 600)
            case .noExtension: original = try file("Photo \(index)", 300)
            case .video: original = try file("Clip \(index).MOV", 300)
            case .otherVolume: original = URL(fileURLWithPath: "/Volumes/esclop-not-mounted/Photo \(index).png")
            case .notAFile: original = try #require(URL(string: "https://example.com/Photo.png"))
            }
            let copy = backupFolder.appendingPathComponent(original.lastPathComponent)
            switch self {
            case .missingBackup: break
            case .linkedBackup: try fm.createSymbolicLink(at: copy, withDestinationURL: original)
            case .deadBackupLink: try fm.createSymbolicLink(atPath: copy.path, withDestinationPath: "gone")
            default: try Data(repeating: 7, count: bytes).write(to: copy)
            }
            backup = copy
            let entry = BackupEntry(
                id: id, original: original, backup: try #require(backup), output: self == .noOutput ? nil : output ?? original,
                requestID: index % 2 == 0 ? UUID() : nil,
                // Whole seconds, as manifests keep, and seven entries to each: ties keep their order.
                createdAt: Date(timeIntervalSince1970: 1_760_000_000 + Double(index * 31 % 40)), bytes: bytes
            )
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            var data = try encoder.encode(entry)
            let manifest = backupFolder.appendingPathComponent("manifest.json")
            switch self {
            case .corrupt: data = Data("not JSON".utf8)
            case .truncated: data = data.prefix(data.count / 2)
            case .emptyManifest: data = Data()
            case .extraKeys: data = Data("{\"later\":[1],".utf8) + data.dropFirst()
            case .manifestIsAFolder: try fm.createDirectory(at: manifest, withIntermediateDirectories: true)
            default: break
            }
            guard self != .noManifest, self != .manifestIsAFolder else { return nil }
            try data.write(to: manifest)
            // A date with a fraction: a rebuilt result's finish is this date to the last bit.
            try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_760_000_100.123_456_7 + Double(index) * 1.37)], ofItemAtPath: manifest.path)
            return entry
        }
    }

    /// Everything an item says, dates to the last bit.
    static func words(_ item: OriginalItem) -> String {
        let (entry, result) = (item.entry, item.result)
        return "\(entry) \(entry.createdAt.timeIntervalSinceReferenceDate) \(result) \(result.startedAt.timeIntervalSinceReferenceDate) \(result.finishedAt.timeIntervalSinceReferenceDate) \(item.inPlace)"
    }

    /// Every path under `folder` with its size, dates and target.
    static func snapshot(_ folder: URL) throws -> [String] {
        try FileManager.default.subpathsOfDirectory(atPath: folder.path).sorted().map { path in
            var info = stat()
            #expect(lstat(folder.appendingPathComponent(path).path, &info) == 0)
            return "\(path) \(info.st_ino) \(info.st_size) \(info.st_mode) \(info.st_mtimespec) \(info.st_ctimespec)"
        }
    }

    @Test func theListIsTheOneReadOneByOne() async throws {
        let harness = Harness()
        let (store, log) = (OriginalsModel(app: harness.model).store, harness.model.service.results)
        let files = harness.temp.url.appendingPathComponent("files", isDirectory: true)
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
        var results: [OptimisationResult] = []
        for index in 0 ..< Case.allCases.count * 8 {
            let (kind, round) = (Case.allCases[index % Case.allCases.count], index / Case.allCases.count)
            guard let entry = try kind.make(index, in: files, backups: store.root), round % 2 == 1 else { continue }
            // Half of them in the log: as they are, for another size, with the backup's path spelt
            // longer, and twice (the newest counts).
            var result = OptimisationResult(
                source: entry.original, output: entry.output ?? entry.original, backup: entry.backup, kind: .image,
                bytesBefore: round == 3 ? 1 : entry.bytes, bytesAfter: 300,
                startedAt: entry.createdAt, finishedAt: entry.createdAt.addingTimeInterval(1)
            )
            if round == 5 { result.backup = URL(string: entry.backup.deletingLastPathComponent().absoluteString + "/x/../" + entry.backup.lastPathComponent.addingPercentEncoding(withAllowedCharacters: .alphanumerics)!) }
            results.append(result)
            if round == 7 {
                result.id = UUID()
                result.bytesAfter = 299
                results.append(result)
            }
        }
        log.append(results)
        try Data("stray".utf8).write(to: store.root.appendingPathComponent(".DS_Store"))
        try FileManager.default.createDirectory(at: store.root.appendingPathComponent("empty"), withIntermediateDirectories: true)

        let before = try Self.snapshot(harness.temp.url)
        let expected = Reference.load(store, log: log)
        let originals = OriginalsModel(app: harness.model)
        for _ in 0 ..< 5 {
            await originals.load()
            #expect(originals.items.map(Self.words) == expected.map(Self.words))
        }
        #expect(originals.totalBytes == expected.reduce(0) { $0 + $1.entry.bytes })
        #expect(store.entries().map(\.id) == store.entries(workers: 4).map(\.id))
        #expect(try Self.snapshot(harness.temp.url) == before, "nothing written, moved or deleted")
        // The set is worth comparing: both answers of each question are in it.
        #expect(expected.count > 200 && expected.count < Case.allCases.count * 8)
        #expect(expected.contains { $0.inPlace } && expected.contains { !$0.inPlace })
        let logged = Set(results.map(\.id))
        #expect(expected.contains { logged.contains($0.result.id) } && expected.contains { !logged.contains($0.result.id) })
        #expect(expected.contains { $0.result.bytesAfter == 299 })
    }

    @Test(arguments: [0, 1, 2, 3, 4, 5, 9, 100])
    func smallSetsKeepTheirOrder(count: Int) async throws {
        #expect(Array(0 ..< count).concurrentMap(workers: 4) { $0 * 2 } == (0 ..< count).map { $0 * 2 })
        let harness = Harness()
        let originals = OriginalsModel(app: harness.model)
        for index in 0 ..< count { _ = try Case.inPlace.make(index, in: harness.temp.url, backups: originals.store.root) }
        await originals.load()
        #expect(originals.loaded)
        #expect(originals.items.count == count)
        #expect(originals.items.map(Self.words) == Reference.load(originals.store, log: harness.model.service.results).map(Self.words))
    }

    /// Changes that come while a load runs start none of their own: one more load follows, and the
    /// first one's list still shows.
    @Test func aBurstOfChangesReadsOnceMore() async throws {
        let harness = Harness()
        let originals = OriginalsModel(app: harness.model)
        let hold = Hold(originals)
        let first = Task { await originals.follow() }
        #expect(await eventually { originals.loads == 1 })
        for _ in 0 ..< 20 { await originals.follow() }
        #expect(originals.loads == 1, "noted, not started")
        _ = try Case.inPlace.make(1, in: harness.temp.url, backups: originals.store.root)
        hold.release()
        await first.value
        #expect(originals.loaded, "the first list shows although changes came meanwhile")
        #expect(await eventually { originals.loads == 2 && originals.items.count == 1 })
        await originals.follow()
        #expect(originals.loads == 3, "a later change is read at once")
    }

    /// A load stuck on a disk that does not answer holds up neither a restore's nor a removal's
    /// load, and its old list never replaces theirs.
    @Test func aStuckLoadHoldsUpNoOther() async throws {
        let harness = Harness()
        let originals = OriginalsModel(app: harness.model)
        _ = try Case.converted.make(1, in: harness.temp.url, backups: originals.store.root)
        await originals.load()
        let item = try #require(originals.items.first)
        #expect(!item.inPlace)
        let hold = Hold(originals)
        let stuck = Task { await originals.follow() }
        #expect(await eventually { originals.loads == 2 })
        // The file Restore would send to the Trash is gone already: tests leave the real one alone.
        try FileManager.default.removeItem(at: item.result.output)
        await originals.restore([item])
        #expect(originals.items.first?.inPlace == true)
        await originals.remove(originals.items)
        #expect(originals.items.isEmpty)
        hold.release()
        await stuck.value
        #expect(originals.items.isEmpty, "the older list stays away")
    }

    /// Makes the model's next load read the backups, then wait for `release`; later ones do not.
    /// The wait holds one of the cooperative pool's threads, of which a CI runner has three, so the
    /// suite is serialized: one is held at a time.
    final class Hold: @unchecked Sendable {
        private let lock = NSLock()
        private var isNext = true
        private let gate = DispatchSemaphore(value: 0)

        @MainActor init(_ originals: OriginalsModel) {
            let read = originals.read
            originals.read = { [self] store, log in
                let list = read(store, log)
                let waits = lock.withLock { defer { isNext = false }; return isNext }
                if waits { gate.wait() }
                return list
            }
        }

        func release() { gate.signal() }
    }
}
