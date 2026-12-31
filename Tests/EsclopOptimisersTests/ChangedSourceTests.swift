// SPDX-License-Identifier: GPL-3.0-or-later
//
// A file that someone replaces or edits while its job runs: the result of the older version never
// goes over it. The fake engine makes the edit itself before it answers, so no test waits for one.

import EsclopCore
@testable import EsclopOptimisers
import Foundation
import Testing

@Suite struct ChangedSourceTests {
    /// Runs `body` with an engine during whose first job `script` runs, in the test's folder.
    private func withEdit(_ script: String, name: String = #function, _ body: (TestWorld, EsclopEngine) async throws -> Void) async throws {
        let world = try await TestWorld(name: name)
        let edit = world.file("edit.sh")
        try "cd '\(world.folder.path)'\n\(script)\n".write(to: edit, atomically: true, encoding: .utf8)
        let client = EngineClient(executable: try await FakeEngine.shared.executable(), environment: ["FAKE_ENGINE_EDIT": edit.path])
        let engine = EsclopEngine(settings: world.settings, backups: world.backups, imageEngine: client, workRoot: world.file("work"))
        do { try await body(world, engine) } catch { Issue.record(error) }
        #expect(FileManager.default.fileExists(atPath: edit.path + ".ran"), "the edit was made")
        await client.shutdown()
        await world.finish()
    }

    private func names(in world: TestWorld) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: world.folder.path).filter { !["backups", "work", "edit.sh.ran"].contains($0) }.sorted()
    }

    @Test(arguments: ["mv newer.png shot.png", "cat newer.png > shot.png; rm newer.png"])
    func theNewerVersionStays(script: String) async throws {
        try await withEdit(script) { world, engine in
            let file = world.file("shot.png"), newer = world.file("newer.png")
            try Fixture.png(file)
            try Fixture.png(newer, width: 400, height: 300)
            let bytes = try Data(contentsOf: newer)
            await #expect(throws: EsclopError.changedMeanwhile) {
                _ = try await engine.optimise(file, request: world.request(file), progress: { _ in })
            }
            #expect(try Data(contentsOf: file) == bytes)
            #expect(!OptimisedMark.isMarked(file), "the watcher may still take it")
            #expect(world.backups.entries().isEmpty, "nothing was replaced, so there is no original to list")
            #expect(try names(in: world) == ["shot.png"], "nothing is left beside it")
            // The next job is the newer version's own, and Undo gives that version back.
            let result = try await engine.optimise(file, request: world.request(file), progress: { _ in })
            #expect(result.bytesBefore == bytes.count && result.width == 400)
            try world.backups.restore(result)
            #expect(try Data(contentsOf: file) == bytes)
        }
    }

    /// In place with a new extension the source is removed instead of replaced: not a newer one.
    @Test func aConversionLeavesTheNewerVersionToo() async throws {
        try await withEdit("mv newer.png shot.png") { world, engine in
            let file = world.file("shot.png"), newer = world.file("newer.png")
            try Fixture.png(file)
            try Fixture.png(newer, width: 400, height: 300)
            let bytes = try Data(contentsOf: newer)
            await #expect(throws: EsclopError.changedMeanwhile) {
                _ = try await engine.convert(file, to: .jpeg, request: world.request(file), progress: { _ in })
            }
            #expect(try Data(contentsOf: file) == bytes)
            #expect(try names(in: world) == ["shot.png"])
            #expect(world.backups.entries().isEmpty)
        }
    }

    /// "Already as small as it gets" was true of the older version only.
    @Test func nothingToGainIsNotSaidOfANewerVersion() async throws {
        try await withEdit("mv newer.png shot.png") { world, engine in
            let file = world.file("shot.png")
            try Fixture.png(file)
            // Its own optimised version has nothing more to gain.
            _ = try await world.engine.optimise(file, request: world.request(file), progress: { _ in })
            for entry in world.backups.entries() { try world.backups.delete(entry) }
            try Fixture.png(world.file("newer.png"), width: 400, height: 300)
            await #expect(throws: EsclopError.changedMeanwhile) {
                _ = try await engine.optimise(file, request: world.request(file), progress: { _ in })
            }
        }
    }

    /// Finder tags, comments and marks are not another version.
    @Test func aTagSetMeanwhileIsNoChange() async throws {
        try await withEdit("xattr -w com.apple.metadata:kMDItemFinderComment note shot.png; chmod 600 shot.png") { world, engine in
            let file = world.file("shot.png")
            try Fixture.png(file)
            let result = try await engine.optimise(file, request: world.request(file), progress: { _ in })
            #expect(result.bytesAfter < result.bytesBefore)
            #expect(world.backups.entries().count == 1)
        }
    }

    /// A result that goes elsewhere replaces nothing: it stays the result of what was read.
    @Test func aResultBesideTheSourceIsKept() async throws {
        try await withEdit("mv newer.png shot.png") { world, engine in
            let file = world.file("shot.png"), newer = world.file("newer.png")
            try Fixture.png(file)
            try Fixture.png(newer, width: 400, height: 300)
            let bytes = try Data(contentsOf: newer)
            let result = try await engine.optimise(file, request: world.request(file, location: .sameFolder), progress: { _ in })
            #expect(result.output != file && result.width == 320)
            #expect(try Data(contentsOf: file) == bytes)
        }
    }

    @Test func aFileThatWentAwayIsNotPutBack() async throws {
        try await withEdit("rm shot.png") { world, engine in
            let file = world.file("shot.png")
            try Fixture.png(file)
            await #expect(throws: EsclopError.self) {
                _ = try await engine.optimise(file, request: world.request(file), progress: { _ in })
            }
            #expect(try names(in: world).isEmpty)
            #expect(world.backups.entries().isEmpty)
        }
    }
}
