// SPDX-License-Identifier: GPL-3.0-or-later
import EsclopCore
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
