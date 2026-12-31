// SPDX-License-Identifier: GPL-3.0-or-later

import EsclopCore
import EsclopIPC
@testable import EsclopMCP
import EsclopPipelines
import Foundation
import Testing

@Suite struct ServiceBehaviour {
    @Test func agentJobsAreGatedAndLogged() async throws {
        let temp = TempDir()
        let file = temp.file("a.png")
        let service = makeService(temp, origin: .mcp)
        await #expect(throws: EsclopError.self) {
            _ = try await service.perform(OptimisationJob(request: OptimisationRequest(sources: [file], origin: .mcp, location: .inPlace), operation: .optimise))
        }
        let report = try await service.perform(OptimisationJob(request: OptimisationRequest(sources: [file], origin: .mcp, location: .sameFolder), operation: .optimise))
        #expect(report.results.count == 1)
        #expect(await service.recentResults(limit: 10).map(\.id) == report.results.map(\.id))
    }

    @Test func originIsStampedByTheService() async throws {
        let temp = TempDir()
        // A request claiming to come from the CLI still counts as the agent's.
        await #expect(throws: EsclopError.self) {
            _ = try await makeService(temp, origin: .mcp).perform(OptimisationJob(
                request: OptimisationRequest(sources: [temp.file("a.png")], origin: .cli, location: .inPlace), operation: .optimise
            ))
        }
    }

    @Test func agentPipelinesRunOnCopies() async throws {
        let temp = TempDir()
        let original = temp.file("photo.png", bytes: 4000)
        let engine = FakeEngine()
        let service = makeService(temp, origin: .mcp, engine: engine)
        _ = try service.writePipeline(name: "shrink", source: "optimise", replace: false)
        let report = try await service.perform(OptimisationJob(
            request: OptimisationRequest(sources: [original], origin: .mcp, location: .sameFolder), operation: .pipeline("shrink")
        ))
        #expect(report.failures.isEmpty, "\(report.failures)")
        let copy = try #require(engine.sources.first)
        #expect(copy != original)
        #expect(copy.lastPathComponent == "photo-esclop.png")
        #expect(report.results.first?.source == copy)
        // With the permission, the pipeline gets the original.
        let allowed = FakeEngine()
        _ = try await makeService(temp, origin: .mcp, allow: [.allowOverwriteOriginals], engine: allowed).perform(OptimisationJob(
            request: OptimisationRequest(sources: [original], origin: .mcp, location: .inPlace), operation: .pipeline("optimise")
        ))
        #expect(allowed.sources == [original])
    }

    @Test func agentPipelinesCannotReplaceFiles() async throws {
        let temp = TempDir()
        let precious = temp.file("Documents/thesis.pdf", bytes: 777)
        let report = try await makeService(temp, origin: .mcp).perform(OptimisationJob(
            request: OptimisationRequest(sources: [temp.file("a.png")], origin: .mcp, location: .sameFolder),
            operation: .pipeline("copy(to: \"\(precious.path)\")")
        ))
        #expect(report.results.isEmpty)
        #expect(report.failures.first?.error.code == "other" || report.failures.first?.error.code == "notPermitted")
        #expect(try Data(contentsOf: precious).count == 777, "the existing file is untouched")
    }

    @Test func cliPipelinesUseTheRunner() async throws {
        let temp = TempDir()
        let file = temp.file("a.png")
        let engine = FakeEngine()
        let report = try await makeService(temp, origin: .cli, engine: engine).perform(OptimisationJob(
            request: OptimisationRequest(sources: [file], origin: .cli), operation: .pipeline("downscale(factor: 0.5) -> convert(to: webp)")
        ))
        #expect(engine.calls == ["downscale:0.5", "convert:webp"])
        #expect(report.results.first?.steps.contains { $0.hasPrefix("downscale") } == true)
    }

    @Test func aLateFailureKeepsWhatEarlierStepsMade() async throws {
        let temp = TempDir()
        let file = temp.file("a.png", bytes: 4000)
        let service = makeService(temp, origin: .cli, engine: BackingUpEngine(backups: temp.url.appendingPathComponent("backups")))
        // This engine cannot watermark: the second step fails after the first shrank the file in place.
        let report = try await service.perform(OptimisationJob(
            request: OptimisationRequest(sources: [file], origin: .cli), operation: .pipeline(#"optimise -> watermark(image: "mark.png")"#)
        ))
        let result = try #require(report.results.first)
        #expect(result.bytesAfter == 2000)
        let failure = try #require(report.failures.first)
        #expect(failure.error.code == "toolMissing")
        #expect(failure.step?.hasPrefix("watermark") == true)
        #expect(JobSummary(operation: "pipeline", report: report).failures.first?.step == failure.step)
        #expect(await service.recentResults(limit: 10).map(\.id) == [result.id])
        _ = try await service.restoreBackup(for: file, deleteBackup: false)
        #expect(try Data(contentsOf: file).count == 4000, "the original is back")
    }

    @Test func badInlinePipelinesNameTheProblem() async {
        let temp = TempDir()
        do {
            _ = try await makeService(temp, origin: .cli).perform(OptimisationJob(
                request: OptimisationRequest(sources: [temp.file("a.png")], origin: .cli), operation: .pipeline("optimize")
            ))
            Issue.record("expected an error")
        } catch let EsclopError.invalidPipeline(message) {
            #expect(message.contains("optimise"), "suggests the right step: \(message)")
        } catch {
            Issue.record("wrong error \(error)")
        }
    }

    @Test func scriptPipelinesNeedPermission() async throws {
        let temp = TempDir()
        let service = makeService(temp, origin: .mcp)
        #expect(throws: EsclopError.self) { try service.writePipeline(name: "s", source: "runScript(code: \"echo hi\")", replace: false) }
        _ = try service.writePipeline(name: "w", source: "convert(to: webp)", replace: false)
        #expect(throws: EsclopError.self) { try service.writePipeline(name: "w", source: "convert(to: avif)", replace: false) }
        #expect(throws: EsclopError.self) { try service.writePipeline(name: "w", source: "convert(to: avif)", replace: true) }
        await #expect(throws: EsclopError.self) {
            _ = try await service.perform(OptimisationJob(
                request: OptimisationRequest(sources: [temp.file("a.png")], origin: .mcp, location: .sameFolder), operation: .pipeline("runShortcut(name: \"x\")")
            ))
        }
        let allowed = makeService(temp, origin: .mcp, allow: [.allowRunScripts, .allowSettingsChanges])
        _ = try allowed.writePipeline(name: "s", source: "runScript(code: \"echo hi\")", replace: false)
        _ = try allowed.writePipeline(name: "w", source: "convert(to: avif)", replace: true)
        #expect(try allowed.context.pipelines.text(of: "w").contains("avif"))
    }

    @Test func automationsNeedPermission() throws {
        let temp = TempDir()
        let service = makeService(temp, origin: .mcp)
        _ = try service.writePipeline(name: "p", source: "optimise", replace: false)
        #expect(throws: EsclopError.self) { try service.attach(.clipboard, to: "p") }
        #expect(throws: EsclopError.self) { try service.writePipeline(name: "auto", source: "---\ntriggers: clipboard\n---\noptimise", replace: false) }
        #expect(throws: Never.self) { try service.writePipeline(name: "agent", source: "---\ntriggers: mcp\n---\noptimise", replace: false) }

        let allowed = makeService(temp, origin: .mcp, allow: [.allowSettingsChanges])
        // One that uploads needs that permission too, to run by itself.
        try allowed.context.pipelines.save(text: "upload(to: \"R2\")", name: "sends", overwrite: true)
        #expect(throws: EsclopError.self) { try allowed.attach(.dropZone, to: "sends") }
        #expect(throws: EsclopError.self) { try allowed.writePipeline(name: "sends-too", source: "---\ntriggers: dropZone\n---\nupload(to: \"R2\")", replace: false) }
        #expect(throws: Never.self) { try allowed.attach(.mcp, to: "sends") }
        let attached = try allowed.attach(.folder(temp.url.path), to: "p")
        #expect(attached.triggers == [.folder(temp.url.path)])
        #expect(throws: EsclopError.self) { try service.deletePipeline("p") }
        #expect(try allowed.detach(.folder(temp.url.path), from: nil) == ["p"])
        try service.deletePipeline("p")
        #expect(!service.context.pipelines.contains("p"))
    }

    @Test func presetsInstallAndBecomeZones() throws {
        let temp = TempDir()
        let cli = makeService(temp, origin: .cli)
        let preset = try #require(PipelineStore.presets.first)
        let zone = try cli.attach(.presetZone, to: preset.name)
        #expect(zone.triggers.contains(.presetZone))
        #expect(cli.context.pipelines.contains(preset.name))
        #expect(throws: EsclopError.self) { try cli.installPreset(preset.name, replace: false) }
        #expect(try cli.detach(.presetZone, from: preset.name) == [preset.name])
        #expect(throws: EsclopError.self) { try makeService(temp, origin: .mcp).installPreset(preset.name, replace: true) }
    }

    @Test func permissionSettingsAreReadOnlyForAgents() async throws {
        let temp = TempDir()
        let service = makeService(temp, origin: .mcp, allow: [.allowSettingsChanges])
        await #expect(throws: EsclopError.self) { _ = try await service.setSetting("allowRunScripts", to: "true") }
        #expect(try await makeService(temp, origin: .cli).setSetting("allowRunScripts", to: "true") == .bool(true))
    }

    @Test func resetGoesThroughTheSameGate() async throws {
        let temp = TempDir()
        let cli = makeService(temp, origin: .cli)
        _ = try await cli.setSetting("allowRunScripts", to: "true")
        #expect(throws: EsclopError.self) { _ = try makeService(temp, origin: .mcp, allow: [.allowSettingsChanges]).resetSetting("allowRunScripts") }
        #expect(try cli.resetSetting("allowRunScripts") == .bool(false))
        #expect(try await cli.setting("allowRunScripts").value == .bool(false))
        #expect(throws: EsclopError.self) { _ = try cli.resetSetting("noSuchSetting") }
    }

    @Test func restoreBringsTheOriginalBack() async throws {
        let temp = TempDir()
        let original = temp.file("photo.jpg", bytes: 100)
        let backup = temp.file("backups/photo.jpg", bytes: 5000)
        let service = makeService(temp, origin: .mcp, allow: [.allowOverwriteOriginals])
        service.results.append([OptimisationResult(source: original, output: original, backup: backup, kind: .image, bytesBefore: 5000, bytesAfter: 100, startedAt: Date(), finishedAt: Date())])
        await #expect(throws: EsclopError.self) { _ = try await service.restoreBackup(for: original, deleteBackup: true) }
        let outcome = try await service.restoreBackup(for: original, deleteBackup: false)
        #expect(outcome.restored == original.path)
        #expect(try Data(contentsOf: original).count == 5000)
        #expect(FileManager.default.fileExists(atPath: backup.path))
        await #expect(throws: EsclopError.self) { _ = try await makeService(temp, origin: .mcp).restoreBackup(for: original, deleteBackup: false) }
    }

    /// Deleting the backup on restore removes its whole entry, so the totals stop counting it.
    @Test func restoreDeletingTheBackupRemovesItsEntry() async throws {
        let temp = TempDir()
        let original = temp.file("photo.jpg", bytes: 5000)
        let service = makeService(temp, origin: .cli)
        let store = BackupStore(root: temp.url.appendingPathComponent("support/backups", isDirectory: true))
        let entry = try store.backUp(original)
        try Data(count: 100).write(to: original)
        service.results.append([OptimisationResult(source: original, output: original, backup: entry.backup, kind: .image, bytesBefore: 5000, bytesAfter: 100, startedAt: Date(), finishedAt: Date())])
        _ = try await service.restoreBackup(for: original, deleteBackup: true)
        #expect(try Data(contentsOf: original).count == 5000)
        #expect(store.entries().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: entry.backup.deletingLastPathComponent().path))
    }

    /// /tmp and /private/tmp are one folder: a restore finds the result by either path.
    @Test func restoreFindsTheResultThroughASymlink() async throws {
        let temp = TempDir()
        let original = temp.file("real/photo.jpg", bytes: 100)
        let backup = temp.file("backups/photo.jpg", bytes: 5000)
        let link = temp.url.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: original.deletingLastPathComponent())
        let service = makeService(temp, origin: .cli)
        service.results.append([OptimisationResult(source: original, output: original, backup: backup, kind: .image, bytesBefore: 5000, bytesAfter: 100, startedAt: Date(), finishedAt: Date())])
        _ = try await service.restoreBackup(for: link.appendingPathComponent("photo.jpg"), deleteBackup: false)
        #expect(try Data(contentsOf: original).count == 5000)
    }

    /// A file that happens to have the old staging name, or another restore's, is not touched.
    @Test func restoreStagesUnderANameOfItsOwn() async throws {
        let temp = TempDir()
        let original = temp.file("photo.jpg", bytes: 100)
        let bystander = temp.file(".photo.jpg.esclop-restore", bytes: 7)
        let backup = temp.file("backups/photo.jpg", bytes: 5000)
        let result = OptimisationResult(source: original, output: original, backup: backup, kind: .image, bytesBefore: 5000, bytesAfter: 100, startedAt: Date(), finishedAt: Date())
        _ = try await makeService(temp, origin: .cli).restoreBackup(of: result, deleteBackup: false)
        #expect(try Data(contentsOf: original).count == 5000)
        #expect(try Data(contentsOf: bystander).count == 7)
        let left = try FileManager.default.contentsOfDirectory(atPath: temp.url.path).filter { $0.contains("esclop-restore") }
        #expect(left == [".photo.jpg.esclop-restore"], "no staging file of its own is left behind")
    }

    /// Edited after it was optimised: the edit goes to the Trash, not into nothing.
    @Test func restoreSetsAnEditedFileAsideInTheTrash() async throws {
        let temp = TempDir()
        let original = temp.file("photo.jpg", bytes: 100)
        let backup = temp.file("backups/photo.jpg", bytes: 5000)
        let service = makeService(temp, origin: .cli)
        service.results.append([OptimisationResult(source: original, output: original, backup: backup, kind: .image, bytesBefore: 5000, bytesAfter: 100, startedAt: Date(), finishedAt: Date())])
        try Data(repeating: 1, count: 300).write(to: original)
        let outcome = try await service.restoreBackup(for: original, deleteBackup: false)
        #expect(try Data(contentsOf: original).count == 5000)
        let trashed = try #require(outcome.movedToTrash?.first)
        defer { try? FileManager.default.removeItem(atPath: trashed) }
        #expect(try Data(contentsOf: URL(fileURLWithPath: trashed)).count == 300, "the edit is in the Trash")
    }

    /// The backup was pruned: the message says so, not "it was not changed in place".
    @Test func aPrunedBackupSaysWhenItWasRemoved() async throws {
        let temp = TempDir()
        let original = temp.file("photo.jpg", bytes: 100)
        let gone = temp.url.appendingPathComponent("backups/photo.jpg")
        let service = makeService(temp, origin: .cli)
        let old = Date().addingTimeInterval(-8 * 86400)
        let expired = OptimisationResult(source: original, output: original, backup: gone, kind: .image, bytesBefore: 5000, bytesAfter: 100, startedAt: old, finishedAt: old)
        await #expect(throws: EsclopError.backupRemoved(file: original.path, afterDays: 7)) { _ = try await service.restoreBackup(of: expired, deleteBackup: false) }
        var recent = expired
        recent.finishedAt = Date()
        await #expect(throws: EsclopError.backupRemoved(file: original.path, afterDays: nil)) { _ = try await service.restoreBackup(of: recent, deleteBackup: false) }
        #expect(EsclopError.backupRemoved(file: original.path, afterDays: 7).code == "fileNotFound", "agents see the code the tool documents")
    }

    @Test func statusReportsPermissionsAndRoute() async {
        let temp = TempDir()
        let status = await makeService(temp, origin: .mcp, allow: [.allowDeleteBackups]).status()
        #expect(status.route == "in-process")
        #expect(!status.app.running)
        #expect(status.permissions["allowDeleteBackups"] == true)
        #expect(status.permissions["allowOverwriteOriginals"] == false)
        #expect(status.engine == "fake")
    }

    @Test func logWindowIsValidated() async {
        await #expect(throws: EsclopError.self) { try await makeService(TempDir(), origin: .cli).logs(window: "yesterday") }
    }

    @Test func triggersParse() throws {
        let temp = TempDir()
        #expect(try PipelineTriggers.parse("Drop Zone") == .dropZone)
        #expect(try PipelineTriggers.parse("clipboard") == .clipboard)
        #expect(try PipelineTriggers.parse(temp.url.path) == .folder(PathInput.abbreviate(temp.url)))
        #expect(try PipelineTriggers.parse("folder(\"\(temp.url.path)\")") == .folder(PathInput.abbreviate(temp.url)))
        #expect(throws: EsclopError.self) { try PipelineTriggers.parse("/no/such/folder") }
        #expect(throws: EsclopError.self) { try PipelineTriggers.parse("sometimes") }
    }
}

/// Optimises in place the way the real engine does: a backup first, then half the bytes.
struct BackingUpEngine: OptimisationEngine {
    let backups: URL

    func optimise(_ source: URL, request: OptimisationRequest, progress: @Sendable (OptimisationProgress) -> Void) async throws -> OptimisationResult {
        let data = try Data(contentsOf: source), store = BackupStore(root: backups)
        let entry = try store.backUp(source)
        try data.prefix(data.count / 2).write(to: source)
        let placed = FileVersion(source)
        try store.setOutput(source, for: entry, placed: placed)
        request.pipelineInput?.wrote(placed, at: source)
        return OptimisationResult(source: source, output: source, backup: entry.backup, kind: .image, bytesBefore: data.count, bytesAfter: data.count / 2, startedAt: Date(), finishedAt: Date())
    }

    func convert(_ source: URL, to format: OutputFormat, request: OptimisationRequest, progress: @Sendable (OptimisationProgress) -> Void) async throws -> OptimisationResult { try await optimise(source, request: request, progress: progress) }
    func downscale(_ source: URL, factor: Double, request: OptimisationRequest, progress: @Sendable (OptimisationProgress) -> Void) async throws -> OptimisationResult { try await optimise(source, request: request, progress: progress) }
    func crop(_ source: URL, to size: CropSize, request: OptimisationRequest, progress: @Sendable (OptimisationProgress) -> Void) async throws -> OptimisationResult { try await optimise(source, request: request, progress: progress) }
    func fit(_ source: URL, underBytes: Int, request: OptimisationRequest, progress: @Sendable (OptimisationProgress) -> Void) async throws -> OptimisationResult { try await optimise(source, request: request, progress: progress) }
    func stripMetadata(_ source: URL, request: OptimisationRequest) async throws -> OptimisationResult { try await optimise(source, request: request) { _ in } }
    func supports(_ url: URL) -> Bool { true }
}
