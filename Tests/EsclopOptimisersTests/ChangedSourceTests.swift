// SPDX-License-Identifier: GPL-3.0-or-later
//
// A file that someone replaces or edits while its job runs: the result of the older version never
// goes over it. The fake engine makes the edit itself before it answers, so no test waits for one.

import EsclopCore
@testable import EsclopOptimisers
import EsclopPipelines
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

    /// A step may name any place: for an agent that may not overwrite, a file there stays, unless
    /// the run made it. The person's own workflows replace it, as before.
    @Test func anAgentsStepsReplaceNothing() async throws {
        let world = try await TestWorld()
        defer { Task { await world.finish() } }
        let file = world.file("shot.png"), taken = world.file("taken.png"), out = world.file("out.png"), second = world.file("second.png")
        try Fixture.png(file)
        try Fixture.png(taken, width: 400, height: 300)
        let bytes = try Data(contentsOf: taken)
        let size = try Data(contentsOf: file).count
        for step in [PipelineStep.targetSize(bytes: size * 2, location: .path(taken.path)), .downscale(factor: 0.5, location: .path(taken.path))] {
            let options = PipelineRunOptions(origin: .mcp, allowDelete: false, temporaryDirectory: world.file("temporary"))
            let refused = await PipelineRunner(engine: world.engine).run(steps: [step], on: [file], options: options)
            #expect(refused.files.first?.status != .completed)
            #expect(try Data(contentsOf: taken) == bytes)
            #expect(world.backups.entries().isEmpty)
            // Over what the same run wrote.
            let twice = await PipelineRunner(engine: world.engine).run(
                steps: [out, second, out].map { .downscale(factor: 0.9, location: .path($0.path)) }, on: [file], options: options
            )
            #expect(twice.files.first?.status == .completed)
            for made in [out, second] { try FileManager.default.removeItem(at: made) }
            for entry in world.backups.entries() { try world.backups.delete(entry) }
        }
        let mine = await PipelineRunner(engine: world.engine).run(
            steps: [.downscale(factor: 0.5, location: .path(taken.path))], on: [file], options: PipelineRunOptions(origin: .app, temporaryDirectory: world.file("temporary"))
        )
        #expect(mine.files.first?.status == .completed)
        #expect(try Data(contentsOf: taken) != bytes)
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

    // MARK: Pipelines

    /// Steps after the first that work on another file and write to the input's path.
    enum WriteBack: String, CaseIterable {
        case crop, otherSpelling, alreadyFits, delete

        func steps(_ file: URL) -> [PipelineStep] {
            let start: [PipelineStep] = [.copy(to: "between.png")]
            switch self {
            case .crop: return start + [.crop(width: 160, location: .path(file.path))]
            case .otherSpelling:
                return start + [.crop(width: 160, location: .path(file.deletingLastPathComponent().appendingPathComponent("SHOT.png").path))]
            case .alreadyFits: return start + [.downscale(factor: 0.5, location: .temporary), .targetSize(bytes: 50_000_000, location: .path(file.path))]
            case .delete: return start + [.downscale(factor: 0.5, location: .temporary), .delete(path: "sourceFile")]
            }
        }
    }

    /// The step reads a copy, so only the pipeline knows which version of the input it started from.
    @Test(arguments: WriteBack.allCases)
    func aStepOnAnotherFileLeavesANewerInput(_ step: WriteBack) async throws {
        try await withEdit("mv newer.png shot.png") { world, engine in
            let file = world.file("shot.png"), newer = world.file("newer.png")
            try Fixture.png(file)
            try Fixture.png(newer, width: 400, height: 300)
            let bytes = try Data(contentsOf: newer)
            var options = PipelineRunOptions(temporaryDirectory: world.file("work"))
            options.backups = world.backups
            let report = await PipelineRunner(engine: engine).run(steps: step.steps(file), on: [file], options: options)
            #expect(report.files[0].cause == .changedMeanwhile, "\(report.files[0].log)")
            #expect(try Data(contentsOf: file) == bytes)
            #expect(world.backups.entries().isEmpty)
            #expect(try names(in: world) == ["between.png", "shot.png"])
        }
    }

    /// What the engine wrote for an earlier step is the run's own version, not someone else's.
    @Test func aPipelineReplacesItsOwnResults() async throws {
        let world = try await TestWorld()
        let file = world.file("shot.png")
        try Fixture.png(file, width: 640, height: 480)
        var options = PipelineRunOptions(temporaryDirectory: world.file("work"))
        options.backups = world.backups
        let back = OutputLocation.path(file.path)
        let steps: [PipelineStep] = [
            .copy(to: "between.png"), .crop(width: 320, location: back), .downscale(factor: 0.5, location: .temporary),
            .crop(width: 80, location: back), .stripExif, .downscale(factor: 0.5, location: .temporary), .copy(to: file.path),
            .targetSize(bytes: 50_000_000, location: .path(world.file("last.png").path)), .copy(to: file.path),
        ]
        let report = await PipelineRunner(engine: world.engine).run(steps: steps, on: [file], options: options)
        #expect(report.files[0].status == .completed, "\(report.files[0].log)")
        await world.finish()
    }

    // MARK: Taking a result back

    /// A conversion in place whose source changed after the result landed takes the result back,
    /// but not a file someone else has saved under its name since.
    @Test(arguments: [false, true])
    func onlyTheResultItselfIsTakenBack(replaced: Bool) async throws {
        let world = try await TestWorld(name: "takenBack-\(replaced)")
        let file = world.file("shot.png"), output = world.file("shot.jpg")
        try Fixture.png(file)
        let read = FileVersion(file)
        let made = world.file("made.jpg")
        try Fixture.jpeg(made)
        #expect(throws: EsclopError.changedMeanwhile) {
            _ = try ResultWriter.place(
                Produced(url: made, steps: [], allowLarger: true), source: file, kind: .image, request: world.request(file),
                started: Date(), read: read, env: world.engine.env
            ) {
                try Data("newer source".utf8).write(to: file)
                if replaced { try Data("theirs".utf8).write(to: output, options: .atomic) }
            }
        }
        #expect(try String(contentsOf: file, encoding: .utf8) == "newer source")
        #expect((try? String(contentsOf: output, encoding: .utf8)) == (replaced ? "theirs" : nil))
        #expect(FileManager.default.fileExists(atPath: output.path) == replaced)
        #expect(world.backups.entries().isEmpty)
        await world.finish()
    }

    /// A file put in the place of an exported page while the page was optimised is not the page.
    @Test func anExportedPageSomeoneReplacedIsNotTheWorkflows() async throws {
        try await withEdit("mv mine.jpg doc-1.jpg") { world, engine in
            let pdf = world.file("doc.pdf"), mine = world.file("mine.jpg")
            try Fixture.pdf(pdf)
            try Fixture.jpeg(mine)
            let bytes = try Data(contentsOf: mine)
            let report = await PipelineRunner(engine: engine).run(steps: [.extractPagesAsImages(format: .jpeg, quality: .low), .copy(to: "sent.jpg")], on: [pdf])
            #expect(report.files[0].cause == .otherFileChanged, "\(report.files[0].log)")
            #expect(try Data(contentsOf: world.file("doc-1.jpg")) == bytes)
            #expect(try names(in: world) == ["doc-1.jpg", "doc.pdf"])
        }
    }

    /// Stopped while its last page is optimised, an export leaves that page neither.
    @Test func anExportCancelledOnItsLastPageLeavesNone() async throws {
        try await withEdit("sleep 0.5") { world, engine in
            let pdf = world.file("doc.pdf"), folder = world.file("pages"), edit = world.file("edit.sh.ran")
            try Fixture.pdf(pdf)
            let export = Task { try await engine.extractPDFPages(pdf, format: .png, dpi: 72, to: folder) }
            while !FileManager.default.fileExists(atPath: edit.path) { try await Task.sleep(for: .milliseconds(5)) }
            export.cancel()
            await #expect(throws: CancellationError.self) { try await export.value }
            #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
        }
    }

    /// A step on another hard link of the input backs up that link: the input's own backup is
    /// still to be made when a later step writes over the input.
    @Test func aStepOnAHardLinkOfTheInputLeavesItsBackupToMake() async throws {
        let world = try await TestWorld()
        defer { Task { await world.finish() } }
        let file = world.file("photo.png"), other = world.file("other.png")
        try Fixture.png(file, width: 300, height: 200)
        let before = try Data(contentsOf: file)
        try FileManager.default.linkItem(at: file, to: other)
        var options = PipelineRunOptions(temporaryDirectory: world.file("work"))
        options.backups = world.backups
        let report = await PipelineRunner(engine: world.engine).run(steps: [.copy(to: other.path), .downscale(factor: 0.5), .copy(to: file.path)], on: [file], options: options)
        let run = report.files[0]
        try #require(run.status == .completed, "\(run.log)")
        #expect(try Data(contentsOf: file) != before)
        var result = OptimisationResult(source: file, output: try #require(run.finalFile), backup: run.originalBackup, kind: .image, bytesBefore: before.count, bytesAfter: Inspect.bytes(file), startedAt: Date(), finishedAt: Date())
        result.placed = run.finalVersion
        try world.backups.restore(result)
        #expect(try Data(contentsOf: file) == before)
    }

    /// A workflow's step on a version that is no longer there makes nothing, wherever it would go.
    @Test func aStepWorksOnlyOnTheVersionItWasGiven() async throws {
        let world = try await TestWorld()
        defer { Task { await world.finish() } }
        let file = world.file("photo.png")
        try Fixture.png(file, width: 300, height: 200)
        var request = world.request(file, location: .path(world.file("made.png").path))
        request.sourceVersion = FileVersion(file)
        try Data(contentsOf: file).write(to: file, options: .atomic)
        await #expect(throws: EsclopError.changedMeanwhile) { try await world.engine.downscale(file, factor: 0.5, request: request, progress: { _ in }) }
        await #expect(throws: EsclopError.changedMeanwhile) { try await world.engine.fit(file, underBytes: 1_000_000, request: request, progress: { _ in }) }
        #expect(!FileManager.default.fileExists(atPath: world.file("made.png").path))
    }

    /// The backup of another file a template names is of the version that is replaced.
    @Test func aFileThatAppearsAtTheDestinationIsKept() throws {
        let folder = try Harness.folder("appears")
        let target = folder.appendingPathComponent("a.png"), staged = folder.appendingPathComponent(".a")
        let empty = Occupant(target)
        try Data("theirs".utf8).write(to: target)
        try Data("ours".utf8).write(to: staged)
        #expect(throws: (any Error).self) { try empty.replace(with: staged) }
        let seen = Occupant(target)
        try Data("theirs again".utf8).write(to: target)
        #expect(throws: EsclopError.changedMeanwhile) { try seen.replace(with: staged) }
        #expect(try String(contentsOf: target, encoding: .utf8) == "theirs again")
        let placed = try Occupant(target).replace(with: staged)
        #expect(placed != nil && placed == FileVersion(target), "a swap keeps the staged file's version")
    }
}
