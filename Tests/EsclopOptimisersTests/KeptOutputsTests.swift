// SPDX-License-Identifier: GPL-3.0-or-later
import EsclopCore
@testable import EsclopOptimisers
import Foundation
import Testing

/// The options popover's estimates hand their files to the job of the choice that is clicked.
@Suite struct KeptOutputsTests {
    /// An engine that keeps its estimates' files under the world's folder.
    private struct Rig {
        let world: TestWorld
        let kept: KeptOutputs
        let engine: EsclopEngine
        var root: URL { world.file("kept") }

        init(name: String = #function, maximumBytes: Int = 200_000_000) async throws {
            world = try await TestWorld(name: name)
            kept = KeptOutputs(root: world.folder.appendingPathComponent("kept", isDirectory: true), maximumBytes: maximumBytes)
            engine = EsclopEngine(
                settings: world.settings, backups: world.backups, imageEngine: world.client,
                workRoot: world.folder.appendingPathComponent("work", isDirectory: true), kept: kept
            )
        }

        func files() -> [URL] {
            let folders = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
            return folders.flatMap { (try? FileManager.default.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil)) ?? [] }
        }

        /// Prices `request` as the popover does, then marks the kept file with an attribute, which
        /// copies keep, so a result shows whether it was placed or encoded again.
        func price(_ file: URL, _ change: (inout OptimisationRequest) -> Void) async throws {
            var request = OptimisationRequest(sources: [file], origin: .dropZone, location: .path(world.file("estimate").path + "/"), showResultUI: false)
            change(&request)
            _ = try await engine.keepingOutputs().optimise(file, request: request) { _ in }
            let made = try #require(files().first)
            try #require(setxattr(made.path, Self.mark, "1", 1, 0, 0) == 0)
        }

        private static let mark = "dev.esclop.test.priced"

        /// The estimate's file, not a second encode. Takes the mark off: the next result at that path
        /// would inherit it.
        func isPlaced(_ result: OptimisationResult) -> Bool { removexattr(result.output.path, Self.mark, 0) == 0 }

        func run(_ file: URL, _ change: (inout OptimisationRequest) -> Void) async throws -> OptimisationResult {
            var request = world.request(file, origin: .dropZone)
            change(&request)
            return try await engine.optimise(file, request: request) { _ in }
        }
    }

    @Test func theChoiceThatWasPricedIsPlacedWithItsBackup() async throws {
        let rig = try await Rig()
        defer { Task { await rig.world.finish() } }
        let file = rig.world.file("shot.png")
        try Fixture.png(file)
        let before = try Data(contentsOf: file)
        // Priced from the copy in the backups, under another name: only the content counts.
        let original = rig.world.file("backup of it.png")
        try before.write(to: original)
        try await rig.price(original) { $0.format = .jpeg }

        // Where it goes is no part of the match: here the settings say it.
        let result = try await rig.run(file) { $0.format = .jpeg; $0.locationFromSettings = true }
        #expect(rig.isPlaced(result))
        #expect(result.output.lastPathComponent == "shot.jpg")
        #expect(result.steps.contains { $0.contains("JPEG") })
        #expect(OptimisedMark.isMarked(result.output))
        #expect(try Data(contentsOf: #require(result.backup)) == before)

        // Undone and picked again: still there.
        try rig.world.backups.restore(result)
        #expect(try await rig.isPlaced(rig.run(file) { $0.format = .jpeg }))
        rig.kept.removeAll()
        #expect(rig.files().isEmpty)
        #expect(rig.kept.isEmpty)
    }

    /// Whatever could change the bytes encodes again: the picture, the choice, a setting.
    @Test func anythingElseIsEncodedAgain() async throws {
        let rig = try await Rig()
        defer { Task { await rig.world.finish() } }
        let file = rig.world.file("shot.png")
        try Fixture.png(file)
        try await rig.price(file) { $0.format = .jpeg }
        let elsewhere = OutputLocation.path(rig.world.file("out").path + "/")

        #expect(try await rig.isPlaced(rig.run(file) { $0.format = .jpeg; $0.location = elsewhere }))
        #expect(try await !rig.isPlaced(rig.run(file) { $0.format = .jpeg; $0.location = elsewhere; $0.downscale = 0.5 }))
        #expect(try await !rig.isPlaced(rig.run(file) { $0.format = .jpeg; $0.location = elsewhere; $0.quality = CompressionQuality(tier: .custom, factor: 40) }))

        let strips = EsclopSettings.stripMetadata.value(in: rig.world.settings)
        #expect(try await !rig.isPlaced(rig.run(file) { $0.format = .jpeg; $0.location = elsewhere; $0.stripMetadata = !strips }))
        #expect(try await rig.isPlaced(rig.run(file) { $0.format = .jpeg; $0.location = elsewhere; $0.stripMetadata = strips }), "the setting's own value, said aloud")

        let factor = EsclopSettings.imageCompression.value(in: rig.world.settings)
        try EsclopSettings.imageCompression.set(factor + 10, in: rig.world.settings)
        #expect(try await !rig.isPlaced(rig.run(file) { $0.format = .jpeg; $0.location = elsewhere }))
        try EsclopSettings.imageCompression.set(factor, in: rig.world.settings)
        #expect(try await rig.isPlaced(rig.run(file) { $0.format = .jpeg; $0.location = elsewhere }))

        // Same path, another picture.
        try FileManager.default.removeItem(at: file)
        try Fixture.png(file, width: 300)
        #expect(try await !rig.isPlaced(rig.run(file) { $0.format = .jpeg; $0.location = elsewhere }))
    }

    /// A kept file that is gone, or an engine that keeps nothing, encodes as before.
    @Test func aMissingFileIsEncodedAgain() async throws {
        let rig = try await Rig()
        defer { Task { await rig.world.finish() } }
        let file = rig.world.file("shot.png")
        try Fixture.png(file)
        let elsewhere = OutputLocation.path(rig.world.file("out").path + "/")
        try await rig.price(file) { $0.format = .jpeg }
        try FileManager.default.removeItem(at: rig.root)
        let result = try await rig.run(file) { $0.format = .jpeg; $0.location = elsewhere }
        #expect(result.bytesAfter > 0 && !rig.isPlaced(result))
        #expect(rig.files().isEmpty, "a job keeps nothing, only an estimate does")
    }

    /// Another file in a kept one's place never takes the original's.
    @Test func anotherFileInItsPlaceIsNotPlaced() async throws {
        let rig = try await Rig()
        defer { Task { await rig.world.finish() } }
        let file = rig.world.file("shot.png")
        try Fixture.png(file)
        try await rig.price(file) { $0.format = .jpeg }
        let kept = try #require(rig.files().first), other = Data("another file".utf8)
        try other.write(to: kept)
        let result = try await rig.run(file) { $0.format = .jpeg }
        #expect(try Data(contentsOf: result.output) != other)
        #expect(rig.files().isEmpty)
    }

    @Test func theOldestGoPastTheLimits() async throws {
        let rig = try await Rig(maximumBytes: 1000)
        defer { Task { await rig.world.finish() } }
        let file = rig.world.file("shot.png")
        try Fixture.png(file)
        func key(_ factor: Int) throws -> KeptOutputs.Key {
            let request = OptimisationRequest(sources: [file], origin: .app, quality: CompressionQuality(tier: .custom, factor: factor))
            return try #require(KeptOutputs.Key(file, kind: .image, plan: Plan(operation: .optimise, request: request, env: rig.engine.env), env: rig.engine.env))
        }
        let made = rig.world.file("made.jpg")
        func keep(_ bytes: Int, _ key: KeptOutputs.Key) throws {
            try Data(repeating: 1, count: bytes).write(to: made)
            rig.kept.keep(Produced(url: made, steps: [], allowLarger: true), for: key, closings: rig.kept.closings)
        }
        let work = try WorkFolder(root: rig.world.file("work"))
        try keep(600, key(1))
        try keep(600, key(2))
        #expect(rig.files().count == 1)
        #expect(try rig.kept.copy(for: key(1), into: work) == nil)
        #expect(try rig.kept.copy(for: key(2), into: work) != nil)
        try keep(1001, key(3))
        #expect(try rig.kept.copy(for: key(3), into: work) == nil, "one file past the limit is not kept")
        for factor in 10 ..< 10 + KeptOutputs.maximumFiles + 3 { try keep(1, key(factor)) }
        #expect(rig.files().count == KeptOutputs.maximumFiles)
    }

    /// An estimate that ends as the popover closes, past its last look at whether it was stopped.
    @Test func nothingIsKeptOnceThePopoverHasClosed() async throws {
        let rig = try await Rig()
        defer { Task { await rig.world.finish() } }
        let file = rig.world.file("shot.png")
        try Fixture.png(file)
        let request = OptimisationRequest(sources: [file], origin: .app)
        let key = try #require(KeptOutputs.Key(file, kind: .image, plan: Plan(operation: .optimise, request: request, env: rig.engine.env), env: rig.engine.env))
        // A job whose result is uploaded finds it too: it only names the version it is for.
        var held = request
        held.sourceVersion = .asked(file)
        held.askedVersions = [file.path: .asked(file)]
        held.workingCopies = [file.path]
        held.staysHere = true
        held.knownVersion = .asked(file)
        held.askedPipeline = Data([1])
        #expect(KeptOutputs.Key(file, kind: .image, plan: Plan(operation: .optimise, request: held, env: rig.engine.env), env: rig.engine.env) == key)
        let produced = Produced(url: file, steps: [], allowLarger: true)
        let started = rig.kept.closings
        rig.engine.dropKeptOutputs()
        rig.kept.keep(produced, for: key, closings: started)
        #expect(rig.kept.isEmpty)
        #expect(rig.files().isEmpty)
        // Open again, it keeps as before.
        rig.kept.keep(produced, for: key, closings: rig.kept.closings)
        #expect(rig.files().count == 1)
    }
}
