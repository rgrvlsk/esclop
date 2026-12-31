// SPDX-License-Identifier: GPL-3.0-or-later
@testable import EsclopCore
import EsclopPipelines
import Foundation
import ImageIO
import PDFKit
import Testing
import UniformTypeIdentifiers

@Suite(.enabled(if: Harness.hasRealEngine)) struct PipelineMetadataTests {
    @Test func pipelineMetadataFollowsItsStepsUnlessAnAgentRunsIt() async throws {
        let world = try await TestWorld(realEngine: true)
        defer { Task { await world.finish() } }
        #expect(EsclopSettings.stripMetadata.value(in: world.settings))
        let runner = PipelineRunner(engine: world.engine)
        for (name, steps, origin, keepsGPS) in [
            ("keep", "convert(to: webp)", RequestOrigin.cli, true),
            ("strip", "convert(to: webp) -> stripExif", .cli, false),
            ("agent", "convert(to: webp)", .mcp, false),
        ] {
            let jpeg = world.file("\(name).jpg")
            try Fixture.jpeg(jpeg)
            let pipeline = try PipelineParser.parse(steps)
            let report = await runner.run(pipeline, on: [jpeg], options: PipelineRunOptions(origin: origin))
            let file = try #require(report.files.first)
            try #require(file.status == .completed, "\(file.log)")
            let output = try #require(file.finalFile)
            #expect(Inspect.type(output) == .webP)
            let gps = Inspect.properties(output)[kCGImagePropertyGPSDictionary]
            #expect((gps != nil) == keepsGPS, "\(name)")
        }
    }

    /// A step that works on a copy and writes over the input returns the input's backup.
    @Test func aStepThatWritesBackToTheInputKeepsItsBackup() async throws {
        let world = try await TestWorld(realEngine: true)
        defer { Task { await world.finish() } }
        for (name, last) in [
            ("crop", "crop(width: 100, height: 100, location: \"%@\")"), ("fit", "targetSize(size: 90MB, location: \"%@\")"),
        ] {
            let photo = world.file("\(name).jpg")
            try Fixture.jpeg(photo)
            let before = try Data(contentsOf: photo)
            let steps = "copy(to: \"\(world.file("middle-\(name).jpg").path)\") -> " + last.replacingOccurrences(of: "%@", with: photo.path)
            let report = await PipelineRunner(engine: world.engine).run(try PipelineParser.parse(steps), on: [photo])
            let file = try #require(report.files.first)
            try #require(file.status == .completed, "\(name): \(file.log)")
            let backup = try #require(file.originalBackup, "\(name)")
            #expect(try Data(contentsOf: backup) == before, "\(name)")
        }
    }

    /// Restore after a step wrote to the input under another spelling, and after several did.
    @Test func whatAWorkflowWroteOverIsRestored() async throws {
        let world = try await TestWorld(realEngine: true)
        defer { Task { await world.finish() } }
        var store = world.backups
        let trashed = world.file("trash")
        try FileManager.default.createDirectory(at: trashed, withIntermediateDirectories: true)
        store.trash = { url in
            let to = trashed.appendingPathComponent(UUID().uuidString)
            try FileManager.default.moveItem(at: url, to: to)
            return to
        }
        let twice = "crop(width: 200, height: 200) -> crop(width: 80, height: 80)"
        let spelt = "copy(to: \"\(world.file("middle.jpg").path)\") -> crop(width: 80, height: 80, location: \"\(world.file("alias.jpg").path)\")"
        for steps in [twice, spelt] {
            for edited in [false, true] {
                let photo = world.file("Alias.jpg")
                try? FileManager.default.removeItem(at: photo)
                try Fixture.jpeg(photo)
                guard FileManager.default.fileExists(atPath: world.file("ALIAS.JPG").path) else { return } // a disk that tells case apart
                let before = try Data(contentsOf: photo)
                let report = await PipelineRunner(engine: world.engine).run(try PipelineParser.parse(steps), on: [photo])
                let file = try #require(report.files.first)
                try #require(file.status == .completed, "\(file.log)")
                let made = try Data(contentsOf: photo)
                #expect(made != before)
                var edit = made
                if edited {
                    edit[made.count - 3] ^= 1
                    try edit.write(to: photo, options: .atomic)
                }
                let backup: URL = try #require(file.originalBackup)
                let result = OptimisationResult(
                    source: photo, output: photo, backup: backup, kind: .image,
                    bytesBefore: before.count, bytesAfter: made.count, startedAt: Date(), finishedAt: Date()
                )
                let restored = try store.restore(result)
                #expect(try Data(contentsOf: photo) == before, "\(steps)")
                #expect(try restored.trashed.map { try Data(contentsOf: $0) } == (edited ? [edit] : []), "\(steps), edited \(edited)")
            }
        }
    }

    @Test func optimiseFirstKeepsGPS() async throws {
        let world = try await TestWorld(realEngine: true)
        defer { Task { await world.finish() } }
        let jpeg = world.file("photo.jpg")
        try Fixture.jpeg(jpeg)
        var pipeline = Pipeline(steps: [.rename(to: "renamed.jpg")])
        pipeline.optimiseFirst = true
        let report = await PipelineRunner(engine: world.engine).run(pipeline, on: [jpeg])
        let file = try #require(report.files.first)
        try #require(file.status == .completed, "\(file.log)")
        let output = try #require(file.finalFile)
        #expect(Inspect.properties(output)[kCGImagePropertyGPSDictionary] != nil)
    }

    @Test func pdfForSendingRemovesTheAuthorWithTheSettingOff() async throws {
        let world = try await TestWorld(realEngine: true)
        defer { Task { await world.finish() } }
        try EsclopSettings.stripMetadata.set(false, in: world.settings)
        let pdf = world.file("letter.pdf")
        try Fixture.pdf(pdf)
        let author = PDFDocumentAttribute.authorAttribute
        try #require(PDFDocument(url: pdf)?.documentAttributes?[author] != nil)
        let preset = try #require(PipelineStore.preset(named: "pdf for sending"))
        let report = await PipelineRunner(engine: world.engine).run(preset, on: [pdf])
        let file = try #require(report.files.first)
        try #require(file.status == .completed, "\(file.log)")
        let output = try #require(file.finalFile)
        let document = try #require(PDFDocument(url: output))
        #expect(document.documentAttributes?[author] == nil)
    }
}
