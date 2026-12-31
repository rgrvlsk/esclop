// SPDX-License-Identifier: GPL-3.0-or-later

import EsclopCore
import EsclopIPC
import EsclopPipelines
@testable import EsclopMCP
import Foundation
import MCP
import Testing

/// A connected client and server over the SDK's in-memory transport.
struct Session {
    let client: Client
    let server: Server
    let engine: FakeEngine
    let temp: TempDir

    enum Elicit: Sendable {
        case unsupported
        case answer([String: Value])
        case decline
        case never
    }

    /// `timeout` only ends a hang: a CI runner once stood still for longer than 5 s, and an answer
    /// given at once came too late.
    static func start(_ elicit: Elicit = .unsupported, allow: [AgentPermission] = [], timeout: TimeInterval = 60) async throws -> Session {
        let temp = TempDir()
        let engine = FakeEngine()
        let service = makeService(temp, origin: .mcp, allow: allow, engine: engine)
        let (clientTransport, serverTransport) = await InMemoryTransport.createConnectedPair()
        let server = try await EsclopMCPServer(service: service, elicitationTimeout: timeout).start(transport: serverTransport)
        var capabilities = Client.Capabilities()
        if case .unsupported = elicit {} else { capabilities.elicitation = .init() }
        let client = Client(name: "esclop-tests", version: "1", capabilities: capabilities)
        await client.withElicitationHandler { _ in
            switch elicit {
            case let .answer(content): return CreateElicitation.Result(action: .accept, content: content)
            case .decline: return CreateElicitation.Result(action: .decline)
            case .never, .unsupported:
                try await Task.sleep(nanoseconds: 30_000_000_000)
                return CreateElicitation.Result(action: .cancel)
            }
        }
        _ = try await client.connect(transport: clientTransport)
        return Session(client: client, server: server, engine: engine, temp: temp)
    }

    /// The text blocks of a tool result and its error flag.
    func call(_ name: String, _ arguments: [String: Value] = [:]) async throws -> (text: String, json: String, isError: Bool) {
        let (content, isError) = try await client.callTool(name: name, arguments: arguments)
        let texts = content.compactMap { item -> String? in
            if case let .text(text, _, _) = item { return text }
            return nil
        }
        return (texts.first ?? "", texts.dropFirst().first ?? "", isError ?? false)
    }

    func stop() async {
        await client.disconnect()
        await server.stop()
    }
}

@Suite(.serialized) struct MCPServerInMemory {
    static let expectedTools: Set<String> = [
        "esclop_optimise", "esclop_convert", "esclop_downscale", "esclop_crop", "esclop_fit_under_size", "esclop_strip_metadata", "esclop_upload",
        "esclop_crop_pdf", "esclop_uncrop_pdf", "esclop_pipeline_list", "esclop_pipeline_show", "esclop_pipeline_write",
        "esclop_pipeline_delete", "esclop_pipeline_run", "esclop_pipeline_attach", "esclop_pipeline_detach", "esclop_pipeline_preset",
        "esclop_settings_schema", "esclop_settings_get", "esclop_settings_set", "esclop_status", "esclop_start_app",
        "esclop_stop_app", "esclop_recent_results", "esclop_restore_backup", "esclop_logs",
    ]

    @Test func listsEveryTool() async throws {
        let session = try await Session.start()
        defer { Task { await session.stop() } }
        let (tools, _) = try await session.client.listTools()
        #expect(Set(tools.map(\.name)) == Self.expectedTools)
    }

    @Test func elicitationFillsAMissingFormat() async throws {
        let session = try await Session.start(.answer(["format": "webp"]))
        defer { Task { await session.stop() } }
        let file = session.temp.file("a.png")
        let result = try await session.call("esclop_convert", ["paths": .array([.string(file.path)])])
        #expect(!result.isError, "\(result.text)")
        #expect(session.engine.calls == ["convert:webp"])
        #expect(result.json.contains("\"savedPercent\""))
        // No place given: the converted file goes where "Converted images go" says, as in the app.
        #expect(session.engine.requests.last?.locationFromSettings == true)
        _ = try await session.call("esclop_convert", ["paths": .array([.string(file.path)]), "format": "webp", "location": "sameFolder"])
        #expect(session.engine.requests.last?.locationFromSettings != true)
    }

    /// `bitrate`, as the CLI's `--bitrate`: the video stream's for videos, the audio's for audio.
    @Test func bitrateGoesToTheStreamItNames() async throws {
        let session = try await Session.start()
        defer { Task { await session.stop() } }
        let video = session.temp.file("clip.mov"), audio = session.temp.file("talk.mp3")
        _ = try await session.call("esclop_optimise", ["paths": .array([.string(video.path)]), "bitrate": 800])
        #expect(session.engine.requests.last?.videoBitrateKbps == 800)
        _ = try await session.call("esclop_convert", ["paths": .array([.string(audio.path)]), "format": "mp3", "bitrate": 96])
        #expect(session.engine.requests.last?.audioBitrateKbps == 96 && session.engine.requests.last?.videoBitrateKbps == nil)
        let refused = try await session.call("esclop_optimise", ["paths": .array([.string(video.path)]), "bitrate": 2])
        #expect(refused.isError && refused.text.contains("kbit/s"))
        let mixed = try await session.call("esclop_optimise", ["paths": .array([.string(video.path), .string(audio.path)]), "bitrate": 96])
        #expect(mixed.isError && mixed.text.contains("a call of its own"), "the audio files would keep theirs without a word")
    }

    /// A call with a progress token hears how its files go, rising, all before the result; a
    /// call without one hears nothing.
    @Test func progressIsSentOnlyWhenAsked() async throws {
        let session = try await Session.start()
        defer { Task { await session.stop() } }
        let heard = Heard()
        await session.client.onNotification(ProgressNotification.self) { message in heard.append(message.params) }
        let files = [session.temp.file("a.png"), session.temp.file("b.png")]
        let paths = Value.array(files.map { .string($0.path) })
        _ = try await session.client.callTool(name: "esclop_optimise", arguments: ["paths": paths, "location": "sameFolder"])
        try await Task.sleep(for: .milliseconds(200))
        #expect(heard.all.isEmpty, "no token, no progress")
        let (_, isError) = try await session.client.callTool(
            name: "esclop_optimise", arguments: ["paths": paths, "location": "sameFolder"], meta: Metadata(progressToken: .string("job-1"))
        )
        #expect(isError != true)
        try await Task.sleep(for: .milliseconds(200))
        let updates = heard.all
        #expect(!updates.isEmpty && updates.allSatisfy { $0.progressToken == .string("job-1") && $0.total == 2 })
        #expect(updates.map(\.progress) == updates.map(\.progress).sorted() && Set(updates.map(\.progress)).count == updates.count, "rising: \(updates.map(\.progress))")
        #expect(updates.last?.progress == 1, "half of each of the two files")
    }

    /// The last step is sent even when it rose by less than a hundredth: a bar reaches the end.
    @Test func progressReachesTheTotal() {
        let sent = SentProgress()
        let progress = JobProgress(files: 1) { value, _, _ in sent.append(value) }
        let file = URL(fileURLWithPath: "/x/a.mp4")
        for fraction in [0.5, 0.995, 0.998, 1.0, 1.0] { progress.update(OptimisationProgress(requestID: UUID(), source: file, fraction: fraction)) }
        #expect(sent.values == [0.5, 0.995, 1.0])
    }

    @Test func aPipelineThatFailsLateIsAnError() async throws {
        let session = try await Session.start()
        defer { Task { await session.stop() } }
        // The fake engine cannot watermark: the result of `optimise` is reported, and the file still failed.
        let result = try await session.call("esclop_pipeline_run", [
            "pipeline": #"optimise -> watermark(image: "mark.png")"#, "paths": .string(session.temp.file("a.png").path),
        ])
        #expect(result.isError, "\(result.text)")
        #expect(result.json.contains("\"step\""), "\(result.json)")
        #expect(session.engine.calls == ["optimise"])
    }

    @Test func declinedElicitationChangesNothing() async throws {
        let session = try await Session.start(.decline)
        defer { Task { await session.stop() } }
        let result = try await session.call("esclop_downscale", ["paths": .string(session.temp.file("a.png").path)])
        #expect(result.isError)
        #expect(result.text.contains("declined"))
        #expect(session.engine.calls.isEmpty)
    }

    @Test func clientsWithoutElicitationGetTheOptions() async throws {
        let session = try await Session.start(.unsupported)
        defer { Task { await session.stop() } }
        let result = try await session.call("esclop_fit_under_size", ["paths": .array([.string(session.temp.file("a.png").path)])])
        #expect(result.isError)
        #expect(result.text.contains("does not support elicitation"))
        #expect(result.text.contains("maxSize"))
        #expect(result.json.contains("needsInput"))
    }

    @Test func agentsCannotOverwriteOrGrantThemselvesPermissions() async throws {
        let session = try await Session.start()
        defer { Task { await session.stop() } }
        let file = session.temp.file("a.png")
        let overwrite = try await session.call("esclop_optimise", ["paths": .array([.string(file.path)]), "location": "inPlace"])
        #expect(overwrite.isError)
        #expect(overwrite.text.contains("allowOverwriteOriginals"))
        let grant = try await session.call("esclop_settings_set", ["key": "allowOverwriteOriginals", "value": "true"])
        #expect(grant.isError)
        #expect(grant.text.contains("only be changed by the person"))
        // Without a location, the result goes next to the original.
        let ok = try await session.call("esclop_optimise", ["paths": .array([.string(file.path)])])
        #expect(!ok.isError, "\(ok.text)")
    }

    @Test func missingFilesAndBadArgumentsAreClear() async throws {
        let session = try await Session.start()
        defer { Task { await session.stop() } }
        let missing = try await session.call("esclop_optimise", ["paths": .array([.string(session.temp.url.appendingPathComponent("nope.png").path)])])
        #expect(missing.isError)
        #expect(missing.json.contains("fileNotFound"))
        let noPaths = try await session.call("esclop_optimise", [:])
        #expect(noPaths.isError)
        #expect(noPaths.text.contains("paths is required"))
        let unknown = try await session.call("esclop_teleport")
        #expect(unknown.isError)
    }

    @Test func pipelineRoundTrip() async throws {
        let session = try await Session.start()
        defer { Task { await session.stop() } }
        let write = try await session.call("esclop_pipeline_write", ["name": "web", "steps": "crop(longEdge: 1600) -> convert(to: webp)"])
        #expect(!write.isError, "\(write.text)")
        let bad = try await session.call("esclop_pipeline_write", ["name": "bad", "steps": "optimize"])
        #expect(bad.isError)
        #expect(bad.text.contains("optimise"))
        let list = try await session.call("esclop_pipeline_list")
        #expect(list.text.contains("web"))
        let show = try await session.call("esclop_pipeline_show", ["name": "web"])
        #expect(show.text.contains("convert(to: webp)"))
        let resource = try await session.client.readResource(uri: "esclop://pipelines/web")
        #expect(resource.contains { $0.text?.contains("webp") == true })
        let attach = try await session.call("esclop_pipeline_attach", ["pipeline": "web", "trigger": "clipboard"])
        #expect(attach.isError, "automations need permission")
        let delete = try await session.call("esclop_pipeline_delete", ["name": "web"])
        #expect(!delete.isError)
        #expect(try await session.call("esclop_pipeline_show", ["name": "web"]).isError)
    }

    @Test func statusSchemaResourcesAndPrompts() async throws {
        let session = try await Session.start(.answer([:]))
        defer { Task { await session.stop() } }
        let status = try await session.call("esclop_status")
        #expect(status.json.contains("\"elicitation\" : true"))
        #expect(status.json.contains("\"allowRunScripts\" : false"))
        let schema = try await session.call("esclop_settings_schema", ["query": "scripts"])
        #expect(schema.text.contains("allowRunScripts"))
        let (resources, _) = try await session.client.listResources()
        #expect(Set(resources.map(\.uri)).isSuperset(of: ["esclop://results/recent", "esclop://settings"]))
        let settings = try await session.client.readResource(uri: "esclop://settings")
        #expect(settings.first?.text?.contains("allowSettingsChanges") == true)
        let (templates, _) = try await session.client.listResourceTemplates()
        #expect(templates.map(\.uriTemplate) == ["esclop://pipelines/{name}"])
        let (prompts, _) = try await session.client.listPrompts()
        #expect(Set(prompts.map(\.name)) == ["write_pipeline", "shrink_for"])
        let write = try await session.client.getPrompt(name: "write_pipeline", arguments: ["goal": "screenshots to webp"])
        guard case let .text(text) = write.messages.first?.content else { Issue.record("no text"); return }
        #expect(text.contains("screenshots to webp"))
        #expect(text.contains("convert"))
        let shrink = try await session.client.getPrompt(name: "shrink_for", arguments: ["platform": "app-store"])
        #expect(!shrink.messages.isEmpty)
        await #expect(throws: (any Error).self) { _ = try await session.client.getPrompt(name: "shrink_for", arguments: ["platform": "fax"]) }
    }
}

@Suite struct Elicitation {
    static let schema = MCP.Elicitation.RequestSchema(properties: ["x": ["type": "string"]])

    /// The question is never answered, so only the 0.3 s timeout can end the call. No clock
    /// check: under a full run's load on a CI runner that sleep ended up to 19 s late.
    @Test(.timeLimit(.minutes(1))) func unansweredQuestionsTimeOut() async {
        let elicitor = Elicitor(supported: { true }, request: { _, _ in
            try await Task.sleep(for: .seconds(3600))
            return CreateElicitation.Result(action: .accept, content: ["x": "late"])
        }, timeout: 0.3)
        do {
            _ = try await elicitor.ask("Which?", schema: Self.schema, missing: "x", options: "a, b")
            Issue.record("expected a timeout")
        } catch let failure as ToolFailure {
            #expect(failure.message.contains("Nobody answered"))
            #expect(failure.message.contains("Pass x (a, b)"))
            #expect(failure.code == "needsInput")
        } catch {
            Issue.record("wrong error \(error)")
        }
    }

    @Test func outcomes() async throws {
        let accept = Elicitor(supported: { true }, request: { _, _ in CreateElicitation.Result(action: .accept, content: ["x": "a"]) }, timeout: 1)
        #expect(try await accept.ask("?", schema: Self.schema, missing: "x", options: "a")["x"] == "a")
        let cancel = Elicitor(supported: { true }, request: { _, _ in CreateElicitation.Result(action: .cancel) }, timeout: 1)
        await #expect(throws: ToolFailure.self) { _ = try await cancel.ask("?", schema: Self.schema, missing: "x", options: "a") }
        let failing = Elicitor(supported: { true }, request: { _, _ in throw MCPError.methodNotFound("nope") }, timeout: 1)
        await #expect(throws: ToolFailure.self) { _ = try await failing.ask("?", schema: Self.schema, missing: "x", options: "a") }
    }
}

@Suite struct Catalog {
    @Test func everyToolIsWellFormed() throws {
        for spec in ToolCatalog.all {
            let tool = spec.tool
            #expect(tool.name.hasPrefix("esclop_"))
            #expect((tool.description ?? "").count >= 80, "\(tool.name) explains itself")
            let schema = try #require(tool.inputSchema.objectValue)
            #expect(schema["type"] == "object")
            let properties = schema["properties"]?.objectValue ?? [:]
            for required in schema["required"]?.arrayValue ?? [] {
                #expect(properties[required.stringValue ?? ""] != nil, "\(tool.name) requires a declared property")
            }
            for (name, property) in properties {
                #expect(property.objectValue?["description"] != nil, "\(tool.name).\(name) has a description")
            }
        }
        #expect(Set(ToolCatalog.all.map(\.tool.name)) == MCPServerInMemory.expectedTools)
    }

    @Test func readOnlyToolsSaySo() {
        let readOnly = ToolCatalog.all.filter { $0.tool.annotations.readOnlyHint == true }.map(\.tool.name)
        #expect(Set(readOnly) == ["esclop_pipeline_list", "esclop_pipeline_show", "esclop_settings_schema", "esclop_settings_get", "esclop_status", "esclop_recent_results", "esclop_logs"])
    }
}

/// Progress notifications a test client received.
final class Heard: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [ProgressNotification.Parameters] = []
    func append(_ update: ProgressNotification.Parameters) { lock.lock(); list.append(update); lock.unlock() }
    var all: [ProgressNotification.Parameters] { lock.lock(); defer { lock.unlock() }; return list }
}

final class SentProgress: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [Double] = []
    func append(_ value: Double) { lock.lock(); list.append(value); lock.unlock() }
    var values: [Double] { lock.lock(); defer { lock.unlock() }; return list }
}

// MARK: - Cancellation

/// An app stand-in whose job holds until it is stopped, as a long ffmpeg run does.
final class HoldingApp: AppRequestHandler, @unchecked Sendable {
    private let lock = NSLock()
    private var started: [OptimisationJob] = []
    private var stopped: [UUID] = []

    var jobs: [OptimisationJob] { lock.withLock { started } }
    var startedJobs: [UUID] { jobs.map(\.id) }
    var stoppedJobs: [UUID] { lock.withLock { stopped } }

    func perform(_ job: OptimisationJob, events: @escaping @Sendable (JobEvent) -> Void) async throws {
        lock.withLock { started.append(job) }
        while !lock.withLock({ stopped.contains(job.id) }) {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    func stop(_ request: StopRequest) async { lock.withLock { stopped += request.ids } }
    func settings(_ command: SettingsCommand, origin: RequestOrigin) async throws -> SettingsReply { throw EsclopError.other("unused") }
    func status() async -> AppStatus { AppStatus(version: "test", pid: getpid(), activeJobs: 0) }
    func recentResults(limit: Int) async -> [OptimisationResult] { [] }
    func quit() async {}
}

@Suite struct ToolCancellation {
    /// The app hears which version of each file to send: the agent's copy, or the file as it was
    /// when the upload was asked for.
    @Test(arguments: [true, false]) func theAppHearsWhichVersionToSend(workflow: Bool) async throws {
        let temp = TempDir()
        let ports = IPCPorts(prefix: "dev.esclop.test.asked.\(UUID().uuidString.prefix(6))")
        let app = HoldingApp()
        let appServer = AppServer(handler: app, ports: ports)
        try appServer.start()
        defer { appServer.stop() }
        let service = makeService(temp, origin: .mcp, allow: [.allowUploads], app: AppClient(ports: ports))
        let file = temp.file("photo.png")
        try Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A] + [UInt8](repeating: 0, count: 100)).write(to: file)
        let call = Task {
            try await service.perform(OptimisationJob(
                request: OptimisationRequest(sources: [file], origin: .mcp, location: .sameFolder), operation: workflow ? .pipeline("upload(to: \"Fake\")") : .upload(target: nil)
            ))
        }
        let deadline = Date().addingTimeInterval(60)
        while app.jobs.isEmpty, Date() < deadline { try await Task.sleep(nanoseconds: 5_000_000) }
        let request = try #require(app.jobs.first).request
        let source = try #require(request.sources.first)
        #expect(source.lastPathComponent == (workflow ? "photo-esclop.png" : "photo.png"))
        #expect(request.askedVersions?[source.path] == FileVersion(source))
        #expect(request.asked(for: source).sourceVersion == FileVersion(source))
        // And which workflow, whatever its name stands for when the app gets to it.
        #expect(try request.askedPipeline.map { try JSONCoding.wireDecoder().decode(Pipeline.self, from: $0) } == (workflow ? service.context.pipelines.resolve("upload(to: \"Fake\")") : nil))
        service.stop([try #require(app.jobs.first).id])
        _ = try? await call.value
    }

    /// A file replaced while the copies for an agent's workflow are made is not sent, nor one that
    /// was not there: the rest of the batch is.
    @Test func aCopyIsMadeOnlyOfWhatWasAskedFor() async throws {
        let temp = TempDir()
        let ports = IPCPorts(prefix: "dev.esclop.test.copies.\(UUID().uuidString.prefix(6))")
        let app = HoldingApp()
        let appServer = AppServer(handler: app, ports: ports)
        try appServer.start()
        defer { appServer.stop() }
        let service = makeService(temp, origin: .mcp, allow: [.allowUploads], app: AppClient(ports: ports))
        let bytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A] + [UInt8](repeating: 0, count: 100))
        let files = (0..<80).map { temp.url.appendingPathComponent("p\($0).png") }
        for file in files.dropLast() { try bytes.write(to: file) }
        let first = temp.url.appendingPathComponent("p0-esclop.png"), late = files[78], theirs = bytes + Data("original".utf8)
        let restoring = Task.detached {
            let deadline = Date().addingTimeInterval(60)
            while !FileManager.default.fileExists(atPath: first.path), Date() < deadline { usleep(50) }
            try theirs.write(to: late, options: .atomic)
        }
        let call = Task {
            try await service.perform(OptimisationJob(request: OptimisationRequest(sources: files, origin: .mcp, location: .sameFolder), operation: .pipeline("upload(to: \"Fake\")")))
        }
        try await restoring.value
        let deadline = Date().addingTimeInterval(60)
        while app.jobs.isEmpty, Date() < deadline { try await Task.sleep(nanoseconds: 5_000_000) }
        let request = try #require(app.jobs.first).request
        #expect(!request.sources.contains(files[79]))
        for source in request.sources {
            #expect(try Data(contentsOf: source) == bytes)
            #expect(request.askedVersions?[source.path] == FileVersion(source))
        }
        #expect(request.sources.count >= 78)
        service.stop([try #require(app.jobs.first).id])
        _ = try? await call.value
    }

    /// Cropping a PDF is no way over a file that is there, for an agent that may not overwrite:
    /// also when the file came after the request was allowed.
    @Test func anAgentsPDFReplacesNothing() async throws {
        let temp = TempDir()
        let taken = temp.file("taken.pdf"), before = try Data(contentsOf: taken)
        let executor = makeService(temp, origin: .mcp).executor
        #expect(!executor.mayOverwrite)
        let request = OptimisationRequest(sources: [temp.file("in.pdf")], origin: .mcp, location: .path(taken.path))
        await #expect(throws: EsclopError.notPermitted(EsclopError.agentOverwriteMessage)) {
            _ = try await executor.process(request.sources[0], job: OptimisationJob(request: request, operation: .uncropPDF)) { _ in }
        }
        #expect(try Data(contentsOf: taken) == before)
    }

    /// A client that cancels a tool call (notifications/cancelled) stops the job the app runs for it.
    @Test func aCancelledCallStopsTheAppsJob() async throws {
        let temp = TempDir()
        let ports = IPCPorts(prefix: "dev.esclop.test.cancel.\(UUID().uuidString.prefix(6))")
        let app = HoldingApp()
        let appServer = AppServer(handler: app, ports: ports)
        try appServer.start()
        defer { appServer.stop() }
        let locations = EsclopLocations(support: temp.url.appendingPathComponent("support", isDirectory: true))
        let service = EsclopService(ServiceContext(
            origin: .mcp, engine: FakeEngine(), engineName: "fake", settings: InMemorySettingsProvider(),
            pipelines: PipelineStore(directory: locations.pipelines, useTrash: false), locations: locations,
            app: AppClient(ports: ports), useApp: true
        ))
        let (clientTransport, serverTransport) = await InMemoryTransport.createConnectedPair()
        let server = try await EsclopMCPServer(service: service).start(transport: serverTransport)
        let client = Client(name: "esclop-tests", version: "1")
        _ = try await client.connect(transport: clientTransport)
        defer { Task { await client.disconnect(); await server.stop() } }

        let file = temp.file("long.mov")
        let call = try await client.send(CallTool.request(.init(name: "esclop_optimise", arguments: ["paths": .array([.string(file.path)])])))
        let deadline = Date().addingTimeInterval(60)
        while app.startedJobs.isEmpty, Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        let job = try #require(app.startedJobs.first)
        try await client.cancelRequest(call.requestID, reason: "the person stopped it")
        while !app.stoppedJobs.contains(job), Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        #expect(app.stoppedJobs == [job])
    }

    /// The client goes (stdin closes): nobody waits for the job the app runs, so it stops.
    @Test func aClosedClientStopsTheAppsJob() async throws {
        let temp = TempDir()
        let ports = IPCPorts(prefix: "dev.esclop.test.close.\(UUID().uuidString.prefix(6))")
        let app = HoldingApp()
        let appServer = AppServer(handler: app, ports: ports)
        try appServer.start()
        defer { appServer.stop() }
        let locations = EsclopLocations(support: temp.url.appendingPathComponent("support", isDirectory: true))
        let service = EsclopService(ServiceContext(
            origin: .mcp, engine: FakeEngine(), engineName: "fake", settings: InMemorySettingsProvider(),
            pipelines: PipelineStore(directory: locations.pipelines, useTrash: false), locations: locations,
            app: AppClient(ports: ports), useApp: true
        ))
        let (clientTransport, serverTransport) = await InMemoryTransport.createConnectedPair()
        // Connected first: this transport drops what the client says before that, and the client would wait for ever.
        try await serverTransport.connect()
        let serving = Task { try await EsclopMCPServer(service: service).serve(transport: serverTransport) }
        let client = Client(name: "esclop-tests", version: "1")
        _ = try await client.connect(transport: clientTransport)

        _ = try await client.send(CallTool.request(.init(name: "esclop_optimise", arguments: ["paths": .array([.string(temp.file("long.mov").path)])])))
        let deadline = Date().addingTimeInterval(60)
        while app.startedJobs.isEmpty, Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        let job = try #require(app.startedJobs.first)
        await client.disconnect()
        while !app.stoppedJobs.contains(job), Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        #expect(app.stoppedJobs == [job])
        try await serving.value
    }
}
