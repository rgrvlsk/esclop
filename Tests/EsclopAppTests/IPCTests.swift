// SPDX-License-Identifier: GPL-3.0-or-later

import EsclopCore
import EsclopIPC
import EsclopMCP
import EsclopPipelines
@testable import EsclopAppKit
import Foundation
import Testing

@MainActor
@Suite struct IPCHandlerTests {
    @Test func agentsCannotOverwriteOriginalsThroughTheApp() async throws {
        let harness = Harness()
        let handler = AppIPCHandler(model: harness.model) {}
        let file = harness.temp.file("a.png")
        await #expect(throws: EsclopError.self) {
            try await handler.perform(harness.job(file, origin: .mcp, location: .inPlace)) { _ in }
        }
        #expect(harness.model.cards.isEmpty)
        #expect(AppModel.size(of: file) == 100_000, "the file is untouched")
        // The CLI may.
        try await handler.perform(harness.job(file, origin: .cli)) { _ in }
        #expect(harness.model.cards.first?.result != nil)
    }

    @Test func settingsFollowTheAgentRules() async throws {
        let harness = Harness()
        let handler = AppIPCHandler(model: harness.model) {}
        await #expect(throws: EsclopError.self) {
            _ = try await handler.settings(.set(key: "allowRunScripts", value: "true"), origin: .mcp)
        }
        await #expect(throws: EsclopError.self) {
            _ = try await handler.settings(.set(key: "stripMetadata", value: "false"), origin: .mcp)
        }
        let reply = try await handler.settings(.set(key: "pauseAutomaticOptimisations", value: "true"), origin: .cli)
        guard case let .value(_, value) = reply else { Issue.record("no value"); return }
        #expect(value == .bool(true))
        #expect(harness.model.paused, "the menu follows a pause set from the CLI")
        guard case let .descriptors(list) = try await handler.settings(.schema(query: "results corner"), origin: .mcp) else { return }
        #expect(list.map(\.key) == ["floatingResultsCorner"])
    }

    @Test func statusAndRecentResults() async throws {
        let harness = Harness()
        let handler = AppIPCHandler(model: harness.model) {}
        _ = await harness.model.run(harness.job(harness.temp.file("a.png")))
        #expect(await handler.status().activeJobs == 0)
        #expect(await handler.recentResults(limit: 5).count == 1)
    }

    /// The app logs a client's result once, with the versions of its files.
    @Test func aClientsResultIsLoggedByTheApp() async throws {
        let harness = Harness(), file = harness.temp.file("a.png")
        let ports = IPCPorts(prefix: "dev.esclop.app-tests.\(UUID().uuidString.prefix(8))")
        let server = AppServer(handler: AppIPCHandler(model: harness.model) {}, ports: ports)
        try server.start()
        defer { server.stop() }
        var context = harness.model.service.context
        (context.origin, context.useApp, context.app) = (.cli, true, AppClient(ports: ports, replyTimeout: 30))
        let report = try await EsclopService(context).perform(harness.job(file, origin: .cli, location: .sameFolder))
        try #require(report.route == "app")
        let log = harness.model.service.results
        #expect(log.recent(limit: 5).first?.madeFrom == FileVersion(file))
        #expect(try String(contentsOf: log.url, encoding: .utf8).split(separator: "\n").count == 1)
    }

    /// The app checks and runs the workflow the client held, not one saved under its name since.
    @Test func aClientsWorkflowIsTheOneItAskedFor() async throws {
        let harness = Harness(), store = harness.model.service.context.pipelines, file = harness.temp.file("a.png")
        try store.save(PipelineParser.parse("copy(to: \"asked.png\")", name: "Mine"))
        var job = harness.job(file, origin: .mcp, location: .sameFolder)
        job.operation = .pipeline("Mine")
        job.request.askedPipeline = try HeldPipeline("Mine", in: store).encoded()
        // An agent may not run scripts, so the check would refuse this one.
        try store.save(PipelineParser.parse("runScript(code: \"true\")", name: "Mine"), overwrite: true)
        try await AppIPCHandler(model: harness.model) {}.perform(job) { _ in }
        #expect(harness.model.recent.first?.output.lastPathComponent == "asked.png")
        // An older client names it only.
        job.request.askedPipeline = nil
        await #expect(throws: EsclopError.self) { try await AppIPCHandler(model: harness.model) {}.perform(job) { _ in } }
    }

    /// The whole route: a client sends a job over the message ports, the app runs it with a
    /// card and streams the result back.
    @Test func cliJobsRouteThroughTheRunningApp() async throws {
        let harness = Harness()
        let ports = IPCPorts(prefix: "dev.esclop.app-tests.\(UUID().uuidString.prefix(8))")
        let server = AppServer(handler: AppIPCHandler(model: harness.model) {}, ports: ports)
        try server.start()
        defer { server.stop() }
        let client = AppClient(ports: ports, replyTimeout: 30)
        #expect(client.isAppRunning)
        let file = harness.temp.file("routed.png", bytes: 50_000)
        let report = try await client.perform(harness.job(file, origin: .cli))
        #expect(report.route == "app")
        #expect(report.results.first?.bytesAfter == 20_000)
        #expect(harness.model.cards.first?.result?.source.lastPathComponent == "routed.png")
        let status = try await client.status()
        #expect(status.pid == ProcessInfo.processInfo.processIdentifier)
    }
}
