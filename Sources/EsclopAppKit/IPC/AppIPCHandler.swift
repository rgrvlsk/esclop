// SPDX-License-Identifier: GPL-3.0-or-later
//
// The app's side of the CLI and MCP protocol. Jobs go into the same queue as the clipboard and
// the drop zone and show the same cards. Every request passes AgentPolicy here again, on the
// origin the client declares: same-user programs are trusted (docs/mcp.md › Permissions).

import AppKit
import EsclopCore
import EsclopIPC
import EsclopMCP
import Foundation

public final class AppIPCHandler: AppRequestHandler {
    let model: AppModel
    let settings: any SettingsProvider
    let terminate: @Sendable @MainActor () -> Void

    @MainActor
    public init(model: AppModel, terminate: @escaping @Sendable @MainActor () -> Void = { NSApp.terminate(nil) }) {
        self.model = model
        settings = model.service.context.settings
        self.terminate = terminate
    }

    public func perform(_ job: OptimisationJob, events: @escaping @Sendable (JobEvent) -> Void) async throws {
        let policy = AgentPolicy(origin: job.request.origin, permissions: settings)
        var usesScripts = false
        var uploads = false
        // One pipeline from the check to the run: the one the client held.
        let held = try HeldPipeline(for: job, in: model.service.context.pipelines)
        var executor = await model.executor(for: job.request.origin)
        executor.hold(held)
        if case let .pipeline(pipeline) = job.operation, let runner = executor.pipelineRunner {
            usesScripts = try runner.usesScripts(pipeline)
            uploads = try runner.usesUploads(pipeline)
        }
        try policy.check(job, pipelineUsesScripts: usesScripts, pipelineUploads: uploads)
        var job = job
        job.request.askedPipeline = nil
        await model.run(job, held: held, events: events)
        try Task.checkCancellation()
    }

    public func stop(_ request: StopRequest) async {
        guard request.remove else { return }
        await model.removeCards(ofJobs: request.ids)
    }

    public func settings(_ command: SettingsCommand, origin: RequestOrigin) async throws -> SettingsReply {
        let policy = AgentPolicy(origin: origin, permissions: settings)
        switch command {
        case let .schema(query):
            return .descriptors(settings.search(query))
        case let .get(key):
            return .value(key: key, value: try settings.value(forKey: key))
        case let .set(key, value):
            try policy.checkSettingsChange(try settings.descriptor(forKey: key))
            let stored = try settings.setValue(value, forKey: key)
            if key == EsclopSettings.pauseAutomaticOptimisations.key {
                await model.pauseChanged(stored.boolValue ?? false)
            }
            return .value(key: key, value: stored)
        }
    }

    public func status() async -> AppStatus {
        AppStatus(version: EsclopVersion.string, pid: ProcessInfo.processInfo.processIdentifier, activeJobs: await model.activeFiles)
    }

    public func recentResults(limit: Int) async -> [OptimisationResult] {
        // The shared log, not the panel's list: it knows what the CLI or an agent restored.
        // Nonisolated: the read runs off the main actor.
        model.service.results.recent(limit: max(0, limit))
    }

    public func quit() async {
        await terminate()
    }
}
