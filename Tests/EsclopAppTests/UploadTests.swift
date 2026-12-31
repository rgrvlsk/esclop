// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import EsclopCore
import EsclopIPC
import EsclopMCP
import EsclopOptimisers
import EsclopPipelines
@testable import EsclopAppKit
import Foundation
import Security
import SwiftUI
import os
import Testing

/// A local S3 server (moto, with signatures checked), started by Scripts/s3-test-server.sh.
struct S3TestServer {
    let endpoint: String
    let bucket: String
    let keys: UploadCredentials
    let pid: Int32

    static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    /// One server for the whole test run (a start takes half a minute on a CI runner), started off
    /// the main actor and stopped when the test process ends. Tests use their own keys in it.
    static func start() async throws -> S3TestServer {
        try await shared.value
    }

    private static let shared = Task.detached { try await launch() }

    /// Awaited, not waited for: the start would otherwise hold one of the cooperative pool's
    /// threads (three on a CI runner) for that half minute, and every other test's sleeps and
    /// timeouts would end late.
    private static func launch() async throws -> S3TestServer {
        let started = try await ProcessRunner.run(
            executable: root.appendingPathComponent("Scripts/s3-test-server.sh"), arguments: ["start"],
            options: ProcessOptions(environment: ["ESCLOP_S3_OWNER": String(ProcessInfo.processInfo.processIdentifier)], timeout: 600)
        )
        guard let json = try JSONSerialization.jsonObject(with: started.stdout) as? [String: Any] else {
            throw EsclopError.other("the S3 test server did not start")
        }
        return S3TestServer(
            endpoint: json["endpoint"] as! String, bucket: json["bucket"] as! String,
            keys: UploadCredentials(accessKeyID: json["accessKeyID"] as! String, secret: json["secret"] as! String),
            pid: Int32(json["pid"] as! Int)
        )
    }

    /// The server outlives each test: it goes when the test process does.
    func stop() {}

    func target(_ name: String = "Local", publicURL: String = "") -> UploadTarget {
        UploadTarget(name: name, endpoint: endpoint, bucket: bucket, region: "us-east-1", path: "tests/%f.%e", publicURL: publicURL)
    }

    /// Reads an object back with a signed GET, as the person's browser would through a public link.
    func read(_ key: String) async throws -> Data {
        let url = target().objectURL(key: key)!
        var request = URLRequest(url: url)
        let empty = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
        let headers = S3Signer.sign(method: "GET", url: url, headers: ["host": S3Signer.hostHeader(url)], payloadHash: empty,
                                    accessKey: keys.accessKeyID, secret: keys.secret, region: "us-east-1", date: Date())
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw EsclopError.fileNotFound(key) }
        return data
    }
}

/// A port on 127.0.0.1 that takes connections and their bytes (the kernel queues them) and never
/// answers.
struct SilentServer {
    let port: UInt16
    private let socket: Int32

    init() throws {
        let socket = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(socket, $0, length) == 0 && listen(socket, 4) == 0 && getsockname(socket, $0, &length) == 0
            }
        }
        guard socket >= 0, bound else { close(socket); throw EsclopError.other("no local port: \(String(cString: strerror(errno)))") }
        self.socket = socket
        port = UInt16(bigEndian: address.sin_port)
    }

    func stop() { close(socket) }
}

/// Uploads against a real S3 server on this Mac: the signature, the link, progress, refusal and
/// cancellation, then the app's paths (a card, an automatic upload, a job from the command line or
/// an agent, a pipeline step).
@MainActor @Suite(.serialized) struct UploadTests {
    static func settings(with target: UploadTarget) -> TestSettings {
        let settings = TestSettings()
        try? EsclopSettings.uploadTargets.set(UploadTarget.encode([target]), in: settings.store)
        return settings
    }

    @Test func aFileGoesUpAndItsLinkPointsAtIt() async throws {
        let server = try await S3TestServer.start()
        defer { server.stop() }
        let temp = TempDir()
        let file = temp.file("photo one.png", bytes: 300_000)
        let target = server.target()
        let fractions = Fractions()
        let link = try await S3Uploader().upload(file, to: target, key: target.key(for: file), credentials: server.keys) { fractions.add($0) }
        #expect(link.absoluteString == "\(server.endpoint)/\(server.bucket)/tests/photo%20one.png")
        #expect(try await server.read("tests/photo one.png") == Data(contentsOf: file), "the bytes arrived whole")
        #expect(fractions.values.last == 1)
        #expect(fractions.values == fractions.values.sorted(), "progress only goes forward")
        // A public link template is what is copied.
        let cdn = server.target(publicURL: "https://files.example.com/{path}")
        #expect(cdn.link(key: "tests/photo one.png")?.absoluteString == "https://files.example.com/tests/photo%20one.png")
        // A copy goes up under the file's own folder and name.
        var byFolder = target
        byFolder.path = "%P/%f.%e"
        let settings = Self.settings(with: byFolder), store = MemoryCredentialStore([target.name: server.keys])
        let copy = temp.file("elsewhere/other.png", bytes: 5)
        let copied = try await AppUploader(settings: settings.store, credentials: store).upload(copy, of: file, to: nil) { _ in }
        #expect(copied.path.hasSuffix(file.path))
    }

    @Test func theTestUploadChecksTheLinkOpensWithoutKeys() async throws {
        let server = try await S3TestServer.start()
        defer { server.stop() }
        let temp = TempDir()
        let file = temp.file("private.png")
        let target = server.target()
        let link = try await S3Uploader().upload(file, to: target, key: target.key(for: file), credentials: server.keys)
        // The bucket is private: its own address does not open for the people the link goes to.
        await #expect(throws: EsclopError.self) { try await S3Uploader().checkLink(link) }
        // The test upload removes its file afterwards.
        try await S3Uploader().delete(target.key(for: file), from: target, credentials: server.keys)
        await #expect(throws: EsclopError.self) { try await server.read(target.key(for: file)) }
    }

    @Test func aWrongSecretIsRefusedAndTheFileStays() async throws {
        let server = try await S3TestServer.start()
        defer { server.stop() }
        let temp = TempDir()
        let file = temp.file("a.png")
        let wrong = UploadCredentials(accessKeyID: server.keys.accessKeyID, secret: "not-the-secret")
        do {
            _ = try await S3Uploader().upload(file, to: server.target(), key: "tests/a.png", credentials: wrong)
            Issue.record("a wrong secret was accepted")
        } catch let error as EsclopError {
            #expect(error.description.contains("SignatureDoesNotMatch"), "the service's reason: \(error)")
            #expect(!error.description.contains("not-the-secret"), "the secret is never in a message")
        }
        #expect(FileManager.default.fileExists(atPath: file.path))
    }

    @Test func anUploadCanBeStopped() async throws {
        // A server that never answers: within the session's 60 s timeout the upload can only end
        // by being stopped, however long other suites hold the main actor (a real server finished
        // all 60 MB first).
        let server = try SilentServer()
        defer { server.stop() }
        let temp = TempDir()
        let file = temp.file("big.mov", bytes: 4_000_000)
        let target = UploadTarget(name: "Silent", endpoint: "http://127.0.0.1:\(server.port)", bucket: "b", region: "us-east-1", path: "%f.%e")
        let keys = UploadCredentials(accessKeyID: "key", secret: "secret")
        let (sending, sent) = AsyncStream<Void>.makeStream()
        let task = Task {
            defer { sent.finish() }
            return try await S3Uploader().upload(file, to: target, key: "big.mov", credentials: keys) { _ in sent.yield() }
        }
        // Stopped once bytes are on their way, so the stop lands mid-upload.
        for await _ in sending { break }
        task.cancel()
        await #expect(throws: EsclopError.cancelled) { try await task.value }
    }

    // MARK: The app

    func harness(_ server: S3TestServer, keys: Bool = true) -> Harness {
        let harness = Harness()
        try? EsclopSettings.uploadTargets.set(UploadTarget.encode([server.target()]), in: harness.settings.store)
        let store = MemoryCredentialStore(keys ? ["Local": server.keys] : [:])
        harness.model.uploader = AppUploader(settings: harness.settings.store, credentials: store)
        return harness
    }

    @Test func aCardUploadsItsResultAndCopiesTheLink() async throws {
        let server = try await S3TestServer.start()
        defer { server.stop() }
        let harness = harness(server)
        await harness.model.run(harness.job(harness.temp.file("a.png")))
        let card = try #require(harness.model.cards.first)
        harness.model.perform(.upload, on: card)
        #expect(await eventually(.seconds(20)) { if case .uploaded = card.upload { true } else { false } })
        let link = try #require(card.link)
        #expect(harness.pasteboard.string(forType: .string) == link.absoluteString, "the link is on the clipboard")
        #expect(card.presentation.capsule == .status(symbol: "link", text: Strings.text("Uploaded · link copied")))
        #expect(card.presentation.actions.contains(.copyLink))
        #expect(try await server.read(UploadTarget.decode(EsclopSettings.uploadTargets.value(in: harness.settings.store))[0].key(for: card.shownFile)).count > 0)
    }

    @Test func aFailedUploadKeepsTheFileAndSaysWhy() async throws {
        let server = try await S3TestServer.start()
        defer { server.stop() }
        let harness = harness(server, keys: false)
        await harness.model.run(harness.job(harness.temp.file("a.png")))
        let card = try #require(harness.model.cards.first)
        harness.model.upload(card)
        #expect(await eventually(.seconds(10)) { if case .failed = card.upload { true } else { false } })
        guard case let .failed(message) = card.upload else { return }
        #expect(message.contains("Local"), "names the target whose keys are missing: \(message)")
        #expect(FileManager.default.fileExists(atPath: card.shownFile.path))
        #expect(card.presentation.actions.first == .retryUpload)
        // With the keys entered, Upload Again goes through.
        try (harness.model.uploader as! AppUploader).credentials.save(server.keys, for: "Local")
        harness.model.perform(.retryUpload, on: card)
        #expect(await eventually(.seconds(20)) { if case .uploaded = card.upload { true } else { false } })
    }

    @Test func resultsFromChosenSourcesUploadOnTheirOwn() async throws {
        let server = try await S3TestServer.start()
        defer { server.stop() }
        let harness = harness(server)
        try EsclopSettings.uploadAutomatically.set(["dropZone"], in: harness.settings.store)
        await harness.model.run(harness.job(harness.temp.file("dropped.png"), origin: .dropZone))
        let dropped = try #require(harness.model.cards.last)
        #expect(await eventually(.seconds(20)) { if case .uploaded = dropped.upload { true } else { false } })
        await harness.model.run(harness.job(harness.temp.file("chosen.png"), origin: .app))
        let chosen = try #require(harness.model.cards.last)
        try await Task.sleep(for: .milliseconds(300))
        #expect(chosen.upload == nil, "a source not in the setting does not upload")
    }

    @Test func aBatchUploadsEveryResultAndEachRowSaysSo() async throws {
        let server = try await S3TestServer.start()
        defer { server.stop() }
        let harness = harness(server)
        try EsclopSettings.uploadAutomatically.set(["dropZone"], in: harness.settings.store)
        try EsclopSettings.batchWindowFrom.set(2, in: harness.settings.store)
        harness.model.optimiseDropped((1 ... 4).map { harness.temp.png("batch-\($0).png") }, harder: false)
        let batch = try #require(harness.model.batch)
        func uploaded(_ row: BatchRow) -> Bool { if case .uploaded = row.upload { true } else { false } }
        #expect(await eventually(.seconds(30)) { batch.rows.count == 4 && batch.rows.allSatisfy(uploaded) })
        #expect(harness.model.cards.isEmpty)
        #expect(BatchPresentation.status(of: batch.rows[0]) == Strings.text("Uploaded · link copied"))
        // Every link at once, one per line in row order, not only the last one.
        let links = batch.rows.compactMap { row -> String? in if case let .uploaded(link, _) = row.upload { link.absoluteString } else { nil } }
        #expect(await eventually { harness.pasteboard.string(forType: .string) == links.joined(separator: "\n") })
    }

    @Test func aJobFromTheCommandLineUploadsThroughTheApp() async throws {
        let server = try await S3TestServer.start()
        defer { server.stop() }
        let harness = harness(server)
        var job = harness.job(harness.temp.png("cli.png"), origin: .cli)
        job.operation = .upload(target: "Local")
        let report = await harness.model.run(job)
        let link = try #require(report.results.first?.link)
        #expect(harness.pasteboard.string(forType: .string) == link.absoluteString)
        #expect(ResultSummary(report.results[0]).line.hasSuffix("→ \(link.absoluteString)"))
        // An agent needs the person's permission, and gets nothing without it.
        var agent = job
        agent.request.origin = .mcp
        let handler = AppIPCHandler(model: harness.model, terminate: {})
        await #expect(throws: EsclopError.self) { try await handler.perform(agent) { _ in } }
        try EsclopSettings.allowUploads.set(true, in: harness.settings.store)
        try await handler.perform(agent) { _ in }
    }

    @Test func aPipelineStepUploadsInTheApp() async throws {
        let server = try await S3TestServer.start()
        defer { server.stop() }
        let harness = harness(server)
        try harness.model.service.context.pipelines.save(PipelineParser.parse("upload(to: \"Local\")", name: "Share"))
        var job = harness.job(harness.temp.png("p.png"))
        job.operation = .pipeline("Share")
        let report = await harness.model.run(job)
        let result = try #require(report.results.first)
        #expect(result.steps.contains { $0.hasPrefix("upload") && $0.contains(server.endpoint) }, "the link is in the run log: \(result.steps)")
        #expect(harness.pasteboard.string(forType: .string)?.hasPrefix(server.endpoint) == true)
    }
}

/// Uploads without a server: where they are refused, and what never leaves the Keychain.
@MainActor @Suite struct UploadRulesTests {
    @Test func outsideTheAppAnUploadNeedsTheApp() async throws {
        let temp = TempDir()
        let executor = JobExecutor(engine: ShrinkingEngine(backups: temp.url, log: RequestLog()))
        let job = OptimisationJob(request: OptimisationRequest(sources: [temp.file("a.png")], origin: .cli), operation: .upload(target: nil))
        let report = await executor.run(job)
        #expect(report.failures.first?.error == .appNotRunning)
    }

    @Test func agentsMayUploadOnlyWhenThePersonAllowsIt() throws {
        let settings = TestSettings()
        let provider = RegistrySettingsProvider(store: settings.store)
        let job = OptimisationJob(request: OptimisationRequest(sources: [], origin: .mcp), operation: .upload(target: nil))
        let policy = AgentPolicy(origin: .mcp, permissions: provider)
        #expect(throws: EsclopError.self) { try policy.check(job) }
        let pipeline = OptimisationJob(request: OptimisationRequest(sources: [], origin: .mcp, location: .sameFolder), operation: .pipeline("x"))
        #expect(throws: EsclopError.self) { try policy.check(pipeline, pipelineUploads: true) }
        #expect(!EsclopSettings.allowUploads.defaultValue, "off until the person turns it on")
        try EsclopSettings.allowUploads.set(true, in: settings.store)
        try policy.check(job)
        try policy.check(pipeline, pipelineUploads: true)
        // The person and the command line are not agents.
        try AgentPolicy(origin: .cli, permissions: RegistrySettingsProvider(store: TestSettings().store)).check(job)
    }

    /// With uploads allowed, an agent still uploads only media: not a text file, not a file with
    /// no extension (a key), not a key or text renamed to a media extension, not an empty file,
    /// not a link named like a photo that points at one. A PNG named .jpg is media. The person
    /// uploads what they like.
    @Test func agentsUploadOnlyImagesVideosPDFsAndAudio() async throws {
        let settings = TestSettings()
        try EsclopSettings.allowUploads.set(true, in: settings.store)
        let policy = AgentPolicy(origin: .mcp, permissions: RegistrySettingsProvider(store: settings.store))
        let temp = TempDir()
        let key = temp.file("id_ed25519")
        let disguised = temp.url.appendingPathComponent("photo.jpg")
        try FileManager.default.createSymbolicLink(at: disguised, withDestinationURL: key)
        func job(_ file: URL, origin: RequestOrigin = .mcp) -> OptimisationJob {
            OptimisationJob(request: OptimisationRequest(sources: [file], origin: origin), operation: .upload(target: nil))
        }
        let renamed = temp.url.appendingPathComponent("renamed.png")
        try FileManager.default.createSymbolicLink(at: renamed, withDestinationURL: temp.file("id_ed25519.png"))
        let pretenders = ["png", "mp4", "pdf", "mp3", "svg"].map { temp.file("key.\($0)") } + ["png", "mp4", "pdf", "mp3", "svg"].map { ext in
            let url = temp.url.appendingPathComponent("notes.\(ext)")
            try? "Notes, not media\n".write(to: url, atomically: true, encoding: .utf8)
            return url
        }
        let empty = temp.url.appendingPathComponent("empty.png")
        FileManager.default.createFile(atPath: empty.path, contents: Data())
        for file in [temp.file("notes.txt"), key, disguised, renamed, empty] + pretenders {
            #expect(throws: EsclopError.self, "\(file.lastPathComponent) is refused") { try policy.check(job(file)) }
            do { try policy.check(job(file)) } catch let error as EsclopError {
                guard case let .notPermitted(message) = error else { Issue.record("not notPermitted: \(error)"); continue }
                #expect(message.contains("only images, videos, PDFs and audio"))
            }
        }
        try policy.check(job(temp.png("photo.png")))
        try policy.check(job(temp.png("really-a-png.jpg")))
        // The person's own uploads are not an agent's.
        try AgentPolicy(origin: .cli, permissions: RegistrySettingsProvider(store: settings.store)).check(job(key, origin: .cli))
        // The app applies the same rule to what an agent sends it.
        let harness = Harness()
        try EsclopSettings.allowUploads.set(true, in: harness.settings.store)
        let handler = AppIPCHandler(model: harness.model, terminate: {})
        await #expect(throws: EsclopError.self) { try await handler.perform(job(disguised)) { _ in } }
        // A pipeline's upload step uploads media only, whoever runs it.
        let host = AppPipelineHost(uploader: AppUploader(settings: settings.store, credentials: MemoryCredentialStore())) { _ in }
        let outcome = try await host.perform(.uploadTo(target: nil), file: key, options: PipelineRunOptions())
        guard case .unavailable = outcome else { Issue.record("the step uploaded a key: \(outcome)"); return }
    }

    @Test func anAutomaticLinkNeverReplacesWhatWasCopiedMeanwhile() async {
        let harness = Harness()
        let link = URL(string: "https://files.example.com/a.png")!
        let since = await harness.model.clipboard.run { $0.changeCount() }
        // L'Esclop's own automatic write in between (a pipeline's copy) does not count as a copy.
        await harness.model.copyToClipboard(text: "own", automatic: true)
        #expect(await harness.model.copyToClipboard(links: [link], since: since))
        #expect(harness.pasteboard.string(forType: .string) == link.absoluteString)
        // The person copies something: the next automatic link stays off the clipboard.
        let before = await harness.model.clipboard.run { $0.changeCount() }
        harness.pasteboard.clearContents()
        harness.pasteboard.setString("mine", forType: .string)
        #expect(await harness.model.copyToClipboard(links: [link], since: before) == false)
        #expect(harness.pasteboard.string(forType: .string) == "mine")
        // Nor when L'Esclop then puts that newer copy's result back over it.
        let result = harness.temp.png("newer.png")
        harness.model.holdOnClipboard([result], at: harness.pasteboard.changeCount)
        harness.pasteboard.clearContents()
        harness.pasteboard.writeObjects([result] as [NSURL])
        harness.model.holdOnClipboard([result], at: harness.pasteboard.changeCount)
        await harness.model.putBackOnClipboard([(result, result)])
        #expect(await harness.model.copyToClipboard(links: [link], since: before) == false)
        // Nor over a Copy the person asked for.
        let start = await harness.model.clipboard.run { $0.changeCount() }
        harness.model.writeClipboard(files: [result])
        #expect(await harness.model.copyToClipboard(links: [link], since: start) == false)
        // Copy Link, which the person asks for, always writes.
        #expect(await harness.model.copyToClipboard(links: [link]))
    }

    @Test func aBatchCopiesItsLinksWhenTheLastUploadFails() async throws {
        let harness = Harness()
        try EsclopSettings.uploadTargets.set(UploadTarget.encode([UploadTarget(name: "Fake", endpoint: "https://s3.example.invalid", bucket: "b")]), in: harness.settings.store)
        try EsclopSettings.uploadAutomatically.set(["dropZone"], in: harness.settings.store)
        try EsclopSettings.batchWindowFrom.set(2, in: harness.settings.store)
        harness.model.uploader = SlowLastUploader()
        harness.model.optimiseDropped(["a.png", "b.png", "last.png"].map(harness.temp.png), harder: false)
        let batch = try #require(harness.model.batch)
        #expect(await eventually { batch.rows.count == 3 && batch.rows.allSatisfy { if case .uploading = $0.upload { false } else { $0.upload != nil } } })
        #expect(await eventually { harness.pasteboard.string(forType: .string) == "https://files.example.com/a.png\nhttps://files.example.com/b.png" })
    }

    /// A copy made while the file was being optimised stays: the automatic link is measured
    /// against the clipboard as the job started, and the card says the link is ready, not copied.
    @Test func anAutomaticLinkKeepsACopyMadeDuringTheJob() async throws {
        let gate = WorkGate(limit: 1)
        let harness = Harness(gate: gate)
        try EsclopSettings.uploadTargets.set(UploadTarget.encode([UploadTarget(name: "Fake", endpoint: "https://s3.example.invalid", bucket: "b")]), in: harness.settings.store)
        try EsclopSettings.uploadAutomatically.set(["dropZone"], in: harness.settings.store)
        harness.model.uploader = SlowLastUploader()
        await gate.acquire()
        let job = Task { await harness.model.run(harness.job(harness.temp.png("video.png"))) }
        #expect(await eventually { harness.model.cards.count == 1 })
        // The job has read the clipboard and waits for its turn; the person copies some text.
        try await Task.sleep(for: .milliseconds(200))
        await harness.clipboardSettles()
        harness.pasteboard.clearContents()
        harness.pasteboard.setString("mine", forType: .string)
        await gate.release()
        _ = await job.value
        let card = try #require(harness.model.cards.first)
        #expect(await eventually { if case .uploaded = card.upload { true } else { false } })
        #expect(harness.pasteboard.string(forType: .string) == "mine")
        #expect(card.presentation.capsule == .status(symbol: "link", text: Strings.text("Uploaded · link ready")))
        #expect(card.presentation.headline == Strings.text("Link ready"))
        // Nothing copied during the next one: its link goes on the clipboard.
        await harness.model.run(harness.job(harness.temp.png("next.png")))
        let next = try #require(harness.model.cards.last)
        #expect(await eventually { if case .uploaded = next.upload { true } else { false } })
        #expect(harness.pasteboard.string(forType: .string) == "https://files.example.com/next.png")
        #expect(next.presentation.capsule == .status(symbol: "link", text: Strings.text("Uploaded · link copied")))
    }

    /// The pipeline editor's Run on several files is one batch; its pipeline's upload steps put
    /// their links on the clipboard together when it ends, and never over a newer copy.
    @Test func aPipelinesLinksGoTogetherAndNeverOverANewerCopy() async throws {
        let gate = WorkGate(limit: 1)
        let harness = Harness(gate: gate)
        harness.model.uploader = SlowLastUploader()
        try EsclopSettings.batchWindowFrom.set(2, in: harness.settings.store)
        try harness.model.service.context.pipelines.save(PipelineParser.parse("upload(to: \"Fake\")", name: "Share"))
        harness.model.runPipeline("Share", on: ["a.png", "b.png", "c.png"].map(harness.temp.png))
        let batch = try #require(harness.model.batch)
        #expect(await eventually { batch.rows.count == 3 && !batch.isRunning })
        #expect(harness.model.cards.isEmpty, "one batch, not a card per file")
        let expected = Set(["a", "b", "c"].map { "https://files.example.com/\($0).png" })
        #expect(await eventually { Set(harness.pasteboard.string(forType: .string)?.split(separator: "\n").map(String.init) ?? []) == expected })
        // A copy made while the next file waits keeps its place.
        await gate.acquire()
        harness.model.runPipeline("Share", on: [harness.temp.png("d.png")])
        #expect(await eventually { harness.model.cards.count == 1 })
        try await Task.sleep(for: .milliseconds(200))
        await harness.clipboardSettles()
        harness.pasteboard.clearContents()
        harness.pasteboard.setString("mine", forType: .string)
        await gate.release()
        #expect(await eventually { harness.model.cards.first?.result != nil })
        await harness.clipboardSettles()
        #expect(harness.pasteboard.string(forType: .string) == "mine")
    }

    // MARK: The upload gate

    /// A two-slot machine with every upload turn taken: a card's upload, the command line's, and
    /// more waiting. A file is optimised meanwhile, and no more uploads go than there are turns.
    @Test func aFileIsOptimisedWhileUploadsHoldEveryTurn() async throws {
        let uploads = WorkGate(limit: 2)
        let (harness, uploader) = try heldUploads(gate: WorkGate(limit: 2), uploadGate: uploads)
        await harness.model.run(harness.job(harness.temp.png("card.png")))
        let card = try #require(harness.model.cards.first)
        harness.model.upload(card)
        let job = Task { await harness.model.run(uploadJob(harness, (1 ... 5).map { "cli-\($0).png" })) }
        #expect(await eventually { uploader.active == 2 })
        #expect(await queued(4, at: uploads))
        let next = Task { await harness.model.run(harness.job(harness.temp.png("next.png"), showUI: false)) }
        #expect(await eventually(.seconds(20)) { harness.model.recent.count == 2 }, "optimised beside them")
        #expect(uploader.active == 2, "the uploads are still going")
        uploader.answer()
        #expect(await next.value.results.count == 1)
        #expect(await job.value.results.count == 5)
        #expect(await eventually { if case .uploaded = card.upload { true } else { false } })
        #expect(uploader.peak == 2, "never more uploads at once than turns")
        #expect(await uploads.inUse == 0)
    }

    /// The other way round: files being optimised do not hold up an upload.
    @Test func anUploadGoesWhileFilesHoldEveryTurn() async throws {
        let gate = WorkGate(limit: 1)
        let (harness, uploader) = try heldUploads(gate: gate, uploadGate: WorkGate(limit: 1))
        uploader.answer()
        await gate.acquire()
        let upload = Task { await harness.model.run(uploadJob(harness, ["a.png"])) }
        #expect(await eventually(.seconds(20)) { harness.model.recent.count == 1 })
        await gate.release()
        #expect(await upload.value.results.count == 1)
        #expect(await gate.inUse == 0, "the upload gave back its own turn, not a file's")
    }

    /// A dropped connection and a stop each give the turn back, so the next upload goes; an
    /// upload stopped while it waits never starts.
    @Test func aFailedOrStoppedUploadGivesItsTurnBack() async throws {
        let uploads = WorkGate(limit: 1)
        let (harness, uploader) = try heldUploads(gate: WorkGate(limit: 1), uploadGate: uploads)
        let dropped = Task { await harness.model.run(uploadJob(harness, ["dropped.png"])) }
        #expect(await eventually { uploader.active == 1 })
        uploader.answer(failing: true)
        #expect(await dropped.value.failures.count == 1)
        #expect(await uploads.inUse == 0)

        uploader.hold()
        let going = Task { await harness.model.run(uploadJob(harness, ["going.png"])) }
        #expect(await eventually { uploader.active == 1 })
        let waiting = Task { await harness.model.run(uploadJob(harness, ["waiting.png"])) }
        #expect(await queued(1, at: uploads))
        waiting.cancel()
        going.cancel()
        #expect(await going.value.failures.first?.error == .cancelled)
        #expect(await waiting.value.failures.first?.error == .cancelled)
        #expect(!uploader.started.contains("waiting.png"))
        #expect(await uploads.inUse == 0)

        // A card's upload, stopped.
        await harness.model.run(harness.job(harness.temp.png("card.png")))
        let card = try #require(harness.model.cards.first)
        harness.model.upload(card)
        #expect(await eventually { uploader.active == 1 })
        harness.model.perform(.cancelUpload, on: card)
        #expect(await eventually { card.upload == nil })
        #expect(await uploads.inUse == 0)
        uploader.answer()
        #expect(await harness.model.run(uploadJob(harness, ["after.png"])).results.count == 1)
    }

    /// Restored while its upload waits for a turn, a file goes up as the result it was, never as
    /// the original with the place it was taken: on its own or by hand.
    @Test func aWaitingUploadNeverSendsTheRestoredOriginal() async throws {
        let (harness, uploader) = try heldUploads(gate: WorkGate(limit: 4), uploadGate: WorkGate(limit: 1))
        let first = Task { await harness.model.run(uploadJob(harness, ["first.png"])) }
        #expect(await eventually { uploader.active == 1 })
        var results: [String: Data] = [:], originals: [String: Data] = [:]
        func optimised(_ file: URL, _ original: Data) throws {
            results[file.lastPathComponent] = try Data(contentsOf: file)
            originals[file.lastPathComponent] = original
        }

        // By hand.
        let byHand = harness.temp.file("by hand.png"), byHandOriginal = try Data(contentsOf: byHand)
        await harness.model.run(harness.job(byHand, origin: .app))
        let handCard = try #require(harness.model.cards.last)
        try optimised(byHand, byHandOriginal)
        harness.model.upload(handCard)
        #expect(await eventually { !copies(named: "by hand.png").isEmpty })

        // On its own.
        try EsclopSettings.uploadAutomatically.set(["dropZone"], in: harness.settings.store)
        let own = harness.temp.file("own.png"), ownOriginal = try Data(contentsOf: own)
        await harness.model.run(harness.job(own, origin: .dropZone))
        let ownCard = try #require(harness.model.cards.last)
        try optimised(own, ownOriginal)
        #expect(await eventually { !copies(named: "own.png").isEmpty })

        for (card, file) in [(handCard, byHand), (ownCard, own)] {
            guard case let .done(result) = card.phase else { Issue.record("not done"); continue }
            _ = try await harness.model.restoreBackup(harness.model.service, result)
            #expect(try Data(contentsOf: file) == originals[file.lastPathComponent])
        }

        uploader.answer()
        _ = await first.value
        for name in ["by hand.png", "own.png"] {
            #expect(await eventually { uploader.sent[name] != nil })
            #expect(uploader.sent[name] == results[name] && uploader.sent[name] != originals[name])
            #expect(await eventually { copies(named: name).isEmpty }, "its copy goes with it")
        }

        // The person's own upload is already on its way: the automatic one stands back.
        uploader.hold()
        #expect(await eventually { ownCard.upload.map { if case .uploading = $0 { false } else { true } } ?? true })
        harness.model.upload(ownCard)
        let byThePerson = ownCard.uploadTurn
        harness.model.upload(ownCard, to: nil, since: 0)
        #expect(ownCard.uploadTurn == byThePerson)
        uploader.answer()
        // Gone before the test ends: a copy left behind would fail the next run.
        #expect(await eventually { copies(named: "own.png").isEmpty })
    }

    /// Restored before the copy for its upload is made: the upload fails, and nothing goes up.
    @Test func anUploadIsOnlyOfTheVersionItWasAskedFor() async throws {
        let (harness, uploader) = try heldUploads(gate: WorkGate(limit: 1), uploadGate: WorkGate(limit: 1))
        uploader.answer()
        let file = harness.temp.file("quick.png"), original = try Data(contentsOf: file)
        await harness.model.run(harness.job(file, origin: .app))
        let card = try #require(harness.model.cards.last)
        harness.model.upload(card)
        try original.write(to: file, options: .atomic)
        #expect(await eventually { if case .failed = card.upload { true } else { false } })
        #expect(uploader.started.isEmpty && copies(named: "quick.png").isEmpty)

        // Not there at the click, and there again right after.
        try FileManager.default.removeItem(at: file)
        harness.model.upload(card)
        try original.write(to: file, options: .atomic)
        #expect(await eventually { if case .failed = card.upload { true } else { false } })
        #expect(uploader.started.isEmpty)
    }

    /// The same for the command line and agents, one file or a batch: replaced after the app has the
    /// job and before its task runs.
    @Test(arguments: [1, 3]) func anExplicitUploadIsOnlyOfTheVersionItWasAskedFor(files: Int) async throws {
        let (harness, uploader) = try heldUploads(gate: WorkGate(limit: 1), uploadGate: WorkGate(limit: 1))
        uploader.answer()
        try EsclopSettings.batchWindowFrom.set(2, in: harness.settings.store)
        let job = uploadJob(harness, (0 ..< files).map { "asked \($0).png" }, showUI: true)
        // On the main actor ahead of the job's own tasks, which are made while `run` has it.
        let model = harness.model
        let other = Task {
            while model.cards.isEmpty, model.batch == nil { await Task.yield() }
            for file in job.request.sources { try? Data("the original, with its place".utf8).write(to: file, options: .atomic) }
        }
        await Task.yield()
        let report = await model.run(job)
        await other.value
        #expect(!uploader.sent.values.contains(Data("the original, with its place".utf8)))
        #expect(report.results.count == uploader.started.count)
    }

    /// An automatic upload is of the version the engine placed, not of what is there once the app
    /// hears of it.
    @Test func anAutomaticUploadIsOnlyOfTheResult() async throws {
        let (harness, uploader) = try heldUploads(gate: WorkGate(limit: 1), uploadGate: WorkGate(limit: 1))
        harness.afterwards.edit { try? Data("the original, with its place".utf8).write(to: $0, options: .atomic) }
        uploader.answer()
        try EsclopSettings.uploadAutomatically.set(["dropZone"], in: harness.settings.store)
        await harness.model.run(harness.job(harness.temp.file("auto.png"), origin: .dropZone))
        let card = try #require(harness.model.cards.last)
        #expect(await eventually { if case .failed = card.upload { true } else { false } })
        #expect(uploader.started.isEmpty)

        // So is a workflow's own step.
        let original = try Data(contentsOf: harness.temp.png("original.png"))
        harness.afterwards.edit { try? original.write(to: $0, options: .atomic) }
        try harness.model.service.context.pipelines.save(PipelineParser.parse("optimise -> upload(to: \"Fake\")", name: "Share"))
        var job = harness.job(harness.temp.file("step.png"), origin: .dropZone)
        job.operation = .pipeline("Share")
        let report = await harness.model.run(job)
        #expect(report.failures.map(\.error) == [.changedMeanwhile], "\(report)")
        #expect(uploader.started.isEmpty)

        // The file a workflow ended with is gone, and another is where the job began.
        let begun = harness.temp.file("begun.png")
        harness.afterwards.edit {
            try? FileManager.default.removeItem(at: $0)
            try? original.write(to: begun, options: .atomic)
        }
        try harness.model.service.context.pipelines.save(PipelineParser.parse("copy(to: \"export.png\") -> optimise", name: "Export"))
        job = harness.job(begun, origin: .dropZone)
        job.operation = .pipeline("Export")
        #expect(await harness.model.run(job).results.map(\.leftNothing) == [true])
        try await Task.sleep(for: .milliseconds(200))
        #expect(uploader.started.isEmpty)
    }

    /// The working copy of an ⌥-drop that waits for its turn is the one made for it, or none.
    @Test func aQueuedDropsCopyIsNotSomeoneElsesFile() async throws {
        let gate = WorkGate(limit: 1)
        let (harness, uploader) = try heldUploads(gate: gate, uploadGate: WorkGate(limit: 1))
        uploader.answer()
        let input = harness.temp.png("source.png"), copy = harness.temp.url.appendingPathComponent("source-optimised.png")
        let theirs = try Data(contentsOf: input) + Data("theirs".utf8)
        try harness.model.service.context.pipelines.save(PipelineParser.parse("upload(to: \"Fake\")", name: "Send"))
        await gate.acquire()
        harness.model.runPresetZone("Send", on: [input], keepOriginals: true)
        try #require(await queued(1, at: gate))
        try theirs.write(to: copy, options: .atomic)
        await gate.release()
        #expect(await eventually { harness.model.cards.first?.isWorking == false })
        #expect(uploader.started.isEmpty)
        #expect(try Data(contentsOf: copy) == theirs)
    }

    /// Making that copy never takes the place of a file that appeared under its name.
    @Test func aDropsCopyReplacesNothing() async throws {
        let temp = TempDir()
        let input = temp.png("shot.png"), copy = temp.url.appendingPathComponent("shot-optimised.png")
        let mine = Data("mine".utf8)
        try mine.write(to: copy)
        await #expect(throws: (any Error).self) { try await AppModel.copy(input, to: copy) }
        #expect(try Data(contentsOf: copy) == mine)
        #expect(try FileManager.default.contentsOfDirectory(atPath: temp.url.path).sorted() == ["shot-optimised.png", "shot.png"])
    }

    /// A workflow that uploads sends the file it was asked for, however long it waits: from a card
    /// and from an agent (whose copy the app gets with its version).
    @Test(arguments: [true, false]) func aQueuedWorkflowUploadsOnlyWhatItWasAskedFor(agent: Bool) async throws {
        let gate = WorkGate(limit: 1)
        let (harness, uploader) = try heldUploads(gate: gate, uploadGate: WorkGate(limit: 1))
        uploader.answer()
        try EsclopSettings.allowUploads.set(true, in: harness.settings.store)
        try harness.model.service.context.pipelines.save(PipelineParser.parse("upload(to: \"Fake\")", name: "Send"))
        let file = harness.temp.png("result.png"), theirs = try Data(contentsOf: file) + Data("with its place".utf8)
        let model = harness.model
        if agent {
            var job = harness.job(file, origin: .mcp)
            job.operation = .pipeline("Send")
            job.request.askedVersions = [file.path: try #require(FileVersion(file))]
            job = try JSONDecoder().decode(OptimisationJob.self, from: JSONEncoder().encode(job))
            // Even before the app has the job.
            try theirs.write(to: file, options: .atomic)
            let report = await model.run(job)
            #expect(report.failures.map(\.error) == [.changedMeanwhile])
        } else {
            await model.run(harness.job(file))
            let card = try #require(model.cards.first)
            await gate.acquire()
            model.runPipeline("Send", on: card)
            try #require(await queued(1, at: gate))
            // Allowed as a picture, so that only its version stops it.
            try theirs.write(to: file, options: .atomic)
            await gate.release()
            #expect(await eventually { model.cards.count == 2 && model.cards.last?.isWorking == false })
        }
        #expect(uploader.started.isEmpty)
    }

    /// A drop on a preset sends the file as it was at the drop, also through the ⌥ copy.
    @Test(arguments: [false, true]) func aPresetDropUploadsWhatWasDropped(keep: Bool) async throws {
        let (harness, uploader) = try heldUploads(gate: WorkGate(limit: 1), uploadGate: WorkGate(limit: 1))
        uploader.answer()
        let file = harness.temp.png("initial.png"), theirs = try Data(contentsOf: file) + Data("with its place".utf8)
        try harness.model.service.context.pipelines.save(PipelineParser.parse("upload(to: \"Fake\")", name: "Send"))
        harness.model.runPresetZone("Send", on: [file], keepOriginals: keep)
        try theirs.write(to: file, options: .atomic)
        #expect(await eventually { !harness.model.cards.isEmpty && harness.model.cards.last?.isWorking == false && harness.model.activeFiles == 0 })
        #expect(uploader.started.isEmpty)
    }

    /// What goes up is the file as it was dropped or copied, whatever way it goes: with ⌥, from the
    /// clipboard, and when an upload follows on its own.
    @Test(arguments: ["drop", "option", "clipboard", "automatic", "automatic option", "automatic plain"])
    func onlyWhatWasDroppedOrCopiedGoesUp(way: String) async throws {
        let gate = WorkGate(limit: 1), automatic = way.hasPrefix("automatic")
        let (harness, uploader) = try heldUploads(gate: gate, uploadGate: WorkGate(limit: 1))
        uploader.answer()
        let model = harness.model
        let file = harness.temp.png("shared.png"), theirs = try Data(contentsOf: file) + Data("with its place".utf8)
        if automatic { try EsclopSettings.uploadAutomatically.set(["dropZone"], in: harness.settings.store) }
        var pipeline = try PipelineParser.parse(automatic ? "copy(to: \"export.png\")" : "upload(to: \"Fake\")", name: "Send")
        if way == "clipboard" { pipeline.triggers = [.clipboard] }
        try model.service.context.pipelines.save(pipeline)
        let option = way.hasSuffix("option")
        if automatic { await gate.acquire() }
        switch way {
        case "clipboard": model.handleClipboard(.optimiseFiles([file], copied: [file], ClipboardCopy(changeCount: 1)))
        case "automatic plain": model.takeDrop(DropIntake(files: [file]), harder: true, keepOriginals: false, zone: nil)
        default: model.takeDrop(DropIntake(files: [file]), harder: false, keepOriginals: option, zone: "Send")
        }
        if automatic { try #require(await queued(1, at: gate)) }
        try theirs.write(to: file, options: .atomic)
        if automatic { await gate.release() }
        // An ⌥ drop refused before its copy is made shows a notice.
        #expect(await eventually { !model.cards.isEmpty && model.cards.last?.isWorking == false && model.activeFiles == 0 })
        await model.cards.last?.uploadTask?.value
        #expect(!uploader.sent.values.contains(theirs))
        if way != "automatic option" { #expect(uploader.started.isEmpty) }
    }

    /// A workflow saved again under its name while a job of it waits is not the one that job runs,
    /// also from a batch row; run again, it is.
    @Test func aQueuedWorkflowKeepsItsSteps() async throws {
        let gate = WorkGate(limit: 1)
        let (harness, uploader) = try heldUploads(gate: gate, uploadGate: WorkGate(limit: 1))
        uploader.answer()
        let model = harness.model, store = model.service.context.pipelines
        try store.save(PipelineParser.parse("copy(to: \"export.png\")", name: "Send"))
        let files = [harness.temp.png("card.png")], many = (0 ..< 3).map { harness.temp.png("row\($0).png") }
        await gate.acquire()
        model.runPresetZone("Send", on: files)
        var job = harness.job(many[0])
        job.request.sources = many
        job.operation = .pipeline("Send")
        let batch = model.openBatch(origin: .app)
        let running = Task { [job] in await model.run(job, batch: batch) }
        try #require(await queued(4, at: gate))
        try store.save(PipelineParser.parse("upload(to: \"Fake\")", name: "Send"), overwrite: true)
        await gate.release()
        #expect(await running.value.failures.isEmpty)
        #expect(await eventually { model.activeFiles == 0 })
        #expect(uploader.started.isEmpty)
        try #require(batch.rows.first).runAgain? { _ in }
        #expect(await eventually { uploader.started.count == 1 })
    }

    /// While something is asked or prepared, the files, a link and the workflow stay as they were:
    /// a workflow saved again meanwhile, a link that leads elsewhere, a folder's file replaced
    /// during the question about it.
    @Test(arguments: ["option", "pixels", "link", "folder", "finder"]) func whatWasChosenStaysChosen(way: String) async throws {
        let (harness, uploader) = try heldUploads(gate: WorkGate(limit: 1), uploadGate: WorkGate(limit: 1))
        uploader.answer()
        let model = harness.model, store = model.service.context.pipelines
        let file = harness.temp.png("shared.png"), bytes = try Data(contentsOf: file), theirs = bytes + Data("with its place".utf8)
        let send = try PipelineParser.parse("upload(to: \"Fake\")", name: "Send"), copy = try PipelineParser.parse("copy(to: \"export.png\")", name: "Send")
        let folder = harness.temp.url.appendingPathComponent("pictures", isDirectory: true), inside = folder.appendingPathComponent("0.png")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for index in 0 ..< 3 { try bytes.write(to: folder.appendingPathComponent("\(index).png")) }
        try EsclopSettings.batchWindowFrom.set(2, in: harness.settings.store)
        try store.save(way == "option" || way == "pixels" ? copy : send)
        switch way {
        case "option":
            model.runPresetZone("Send", on: [file], keepOriginals: true)
            try store.save(send, overwrite: true)
            try theirs.write(to: file, options: .atomic)
        case "pixels":
            model.optimiseImageData(bytes, type: .png, aggressive: false, copy: ClipboardCopy(changeCount: 1), pipeline: { _ in copy })
            try store.save(send, overwrite: true)
        case "link":
            let link = harness.temp.url.appendingPathComponent("latest.png"), other = harness.temp.png("other.png")
            try theirs.write(to: other)
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
            model.takeDrop(DropIntake(files: [link]), harder: false, keepOriginals: false, zone: "Send")
            try FileManager.default.removeItem(at: link)
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: other)
        case "folder":
            model.confirmFolders = { _, _ in (try? theirs.write(to: inside, options: .atomic)) != nil }
            model.takeDrop(DropIntake(files: [folder]), harder: false, keepOriginals: false, zone: "Send")
        default:
            // The Finder's menu, with its results uploaded on their own.
            try EsclopSettings.uploadAutomatically.set(["finder"], in: harness.settings.store)
            model.chooseBatch = { _, _ in
                try? theirs.write(to: inside, options: .atomic)
                return OptimiseChoice(compression: .adaptive)
            }
            model.optimise(PathInput.expand([folder], recursive: true), origin: .finder)
        }
        #expect(await eventually { (!model.cards.isEmpty || model.batch != nil) && model.batch?.isRunning != true && model.cards.allSatisfy { !$0.isWorking } && model.activeFiles == 0 })
        #expect(await eventually { model.uploadsUnderWay.isEmpty })
        #expect(!uploader.sent.values.contains(theirs))
        #expect(uploader.started.count == ["option": 0, "pixels": 0, "link": 1][way, default: 2])
    }

    /// The same for what starts later: a workflow saved, or a file or folder swapped, between the
    /// drop or copy and its work.
    @Test(arguments: ["preset", "plain", "web", "question", "clipboard", "file to link", "link's file", "option link", "file to folder", "folder to link"])
    func whatWasDroppedStaysDropped(way: String) async throws {
        let (harness, uploader) = try heldUploads(gate: WorkGate(limit: 1), uploadGate: WorkGate(limit: 1))
        uploader.answer()
        let model = harness.model, store = model.service.context.pipelines, fm = FileManager.default
        let file = harness.temp.png("shared.png"), theirs = try Data(contentsOf: file) + Data("with its place".utf8)
        let hidden = harness.temp.url.appendingPathComponent("private", isDirectory: true), folder = harness.temp.url.appendingPathComponent("pictures", isDirectory: true)
        for each in [hidden, folder] { try fm.createDirectory(at: each, withIntermediateDirectories: true) }
        let secret = hidden.appendingPathComponent("secret.png")
        try theirs.write(to: secret)
        for index in 0 ..< 3 { try fm.copyItem(at: file, to: folder.appendingPathComponent("\(index).png")) }
        try EsclopSettings.batchWindowFrom.set(2, in: harness.settings.store)
        func pipeline(_ text: String) throws -> Pipeline {
            var made = try PipelineParser.parse(text, name: "Send")
            made.triggers = [way == "clipboard" ? .clipboard : .dropZone]
            return made
        }
        let send = try pipeline("upload(to: \"Fake\")"), harmless = try pipeline("copy(to: \"export-%f.png\")")
        let swaps = way.contains("link") || way.contains("folder")
        try store.save(swaps ? send : harmless)
        func swap(_ item: URL, for target: URL) throws {
            try fm.removeItem(at: item)
            try fm.createSymbolicLink(at: item, withDestinationURL: target)
        }
        func drop(_ item: URL, zone: String? = nil, keep: Bool = false) {
            model.takeDrop(DropIntake(files: [item]), harder: false, keepOriginals: keep, zone: zone)
        }
        switch way {
        case "preset": drop(file, zone: "Send")
        case "web": model.takeDrop(DropIntake(addresses: [URL(string: "https://example.com/a.png")!]), harder: false, keepOriginals: false, zone: "Send", download: { _, _ in file })
        case "question":
            model.confirmFolders = { _, _ in (try? store.save(send, overwrite: true)) != nil }
            drop(folder)
        case "clipboard": model.handleClipboard(harness.copy(files: [file]))
        case "link's file", "option link":
            let link = harness.temp.url.appendingPathComponent("latest.png")
            try fm.createSymbolicLink(at: link, withDestinationURL: file)
            drop(link, keep: way == "option link")
            try swap(file, for: secret)
        case "file to link":
            drop(file)
            try swap(file, for: secret)
        case "file to folder":
            drop(file)
            try fm.removeItem(at: file)
            try fm.moveItem(at: hidden, to: file)
        case "folder to link":
            drop(folder)
            try swap(folder, for: hidden)
        default: drop(file)
        }
        if !swaps, way != "question" { try store.save(send, overwrite: true) }
        #expect(await eventually { (!model.cards.isEmpty || model.batch != nil) && model.batch?.isRunning != true && model.cards.allSatisfy { !$0.isWorking } && model.activeFiles == 0 })
        #expect(uploader.started.isEmpty)
    }

    /// Files opened one after another while the app starts: each with the workflows of its moment.
    @Test func filesOpenedEarlyKeepTheirWorkflows() throws {
        let temp = TempDir(), first = temp.png("one.png"), second = temp.png("two.png"), third = temp.png("three.png")
        let old = try PipelineParser.parse("copy(to: \"old.png\")", name: "Drop"), new = try PipelineParser.parse("copy(to: \"new.png\")", name: "Drop")
        var early = OpenedEarly()
        for (file, pipeline) in [(first, old), (second, new), (third, new)] { early.add(ChosenFiles([file]), pipelines: [pipeline]) }
        #expect(early.drops.map(\.files.urls) == [[first], [second, third]])
        #expect(early.drops.map(\.pipelines) == [[old], [new]])
    }

    /// A folder that takes a dropped file's name is not that file: no workflow moves or copies it.
    @Test(arguments: [false, true]) func aFolderInTheFilesPlaceStays(keep: Bool) async throws {
        let harness = Harness(), model = harness.model, fm = FileManager.default
        let file = harness.temp.png("shared.png"), notes = file.appendingPathComponent("notes.txt")
        try model.service.context.pipelines.save(PipelineParser.parse("rename(to: \"moved.png\")", name: "Rename"))
        model.takeDrop(DropIntake(files: [file]), harder: false, keepOriginals: keep, zone: "Rename")
        try fm.removeItem(at: file)
        try fm.createDirectory(at: file, withIntermediateDirectories: true)
        try Data([1]).write(to: notes)
        #expect(await eventually { !model.cards.isEmpty && model.cards.allSatisfy { !$0.isWorking } && model.activeFiles == 0 })
        #expect(fm.fileExists(atPath: notes.path))
        #expect(try fm.contentsOfDirectory(atPath: harness.temp.url.path).filter { $0.hasSuffix(".png") } == ["shared.png"])
    }

    /// A folder keeps its place while files come and go in it.
    @Test func aDroppedFolderThatGrowsIsStillRead() async throws {
        let temp = TempDir(), folder = temp.url.appendingPathComponent("pictures", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let chosen = ChosenFiles([folder, temp.png("alone.png")])
        for index in 0 ..< 2 { try Data([1]).write(to: folder.appendingPathComponent("\(index).png")) }
        let (files, versions) = chosen.media()
        #expect(files.map(\.lastPathComponent) == ["0.png", "1.png", "alone.png"])
        #expect(files.allSatisfy { versions[$0.path] == FileVersion($0) })
    }

    /// A copied file that changed before its workflow's copy was made: Try Again does not run the
    /// workflow on the file itself.
    @Test(arguments: [false, true]) func tryingAChangedCopyAgainLeavesTheFile(batch: Bool) async throws {
        let (harness, uploader) = try heldUploads(gate: WorkGate(limit: 1), uploadGate: WorkGate(limit: 1))
        uploader.answer()
        let model = harness.model, file = harness.temp.png("shared.png"), theirs = try Data(contentsOf: file) + Data("with its place".utf8)
        var pipeline = try PipelineParser.parse("rename(to: \"moved.png\")\nupload(to: \"Fake\")", name: "Send")
        pipeline.triggers = [.clipboard]
        try model.service.context.pipelines.save(pipeline)
        try EsclopSettings.batchWindowFrom.set(2, in: harness.settings.store)
        model.handleClipboard(harness.copy(files: batch ? [file, harness.temp.png("second.png")] : [file]))
        try theirs.write(to: file, options: .atomic)
        func ended() -> Bool { (!model.cards.isEmpty || model.batch != nil) && model.batch?.isRunning != true && model.cards.allSatisfy { !$0.isWorking } && model.activeFiles == 0 }
        try #require(await eventually { ended() })
        if let batch = model.batch {
            #expect(batch.retriable.map(\.source.lastPathComponent) == ["shared.png"])
            model.retryFailed(batch)
        } else {
            model.cards.forEach { $0.retry?() }
        }
        try #require(await eventually { ended() })
        #expect(try Data(contentsOf: file) == theirs)
        #expect(!FileManager.default.fileExists(atPath: harness.temp.url.appendingPathComponent("moved.png").path))
        #expect(!uploader.sent.values.contains(theirs))
    }

    /// A copied file replaced before its workflow's copy is made fails: no other operation runs on
    /// the new one, and it stays as it is.
    @Test func aCopiedFileThatChangesFails() async throws {
        let (harness, uploader) = try heldUploads(gate: WorkGate(limit: 1), uploadGate: WorkGate(limit: 1))
        uploader.answer()
        let file = harness.temp.png("shared.png"), theirs = try Data(contentsOf: file) + Data("with its place".utf8)
        var pipeline = try PipelineParser.parse("upload(to: \"Fake\")", name: "Send")
        pipeline.triggers = [.clipboard]
        try harness.model.service.context.pipelines.save(pipeline)
        harness.model.handleClipboard(.optimiseFiles([file], copied: [file], ClipboardCopy(changeCount: 1)))
        try theirs.write(to: file, options: .atomic)
        #expect(await eventually { harness.model.cards.last?.isWorking == false && harness.model.activeFiles == 0 })
        guard case .failed = harness.model.cards.last?.phase else { return #expect(Bool(false), "the card says it failed") }
        #expect(harness.requests.requests.isEmpty && uploader.started.isEmpty)
        #expect(try Data(contentsOf: file) == theirs)
    }

    /// One file under two spellings of its address is no reason to stop.
    @Test func twoAddressesOfOneFileDrop() async throws {
        let harness = Harness()
        let file = harness.temp.png("shared.png"), same = try #require(URL(string: "file://localhost" + file.path))
        harness.model.takeDrop(DropIntake(files: [file, same]), harder: true, keepOriginals: false, zone: nil)
        #expect(await eventually { !harness.model.cards.isEmpty && harness.model.cards.allSatisfy { !$0.isWorking } && harness.model.activeFiles == 0 })
    }

    /// Undo also stops an upload that shows nowhere: a quiet workflow's, or one whose card has gone.
    @Test func undoStopsAQuietUpload() async throws {
        let uploads = WorkGate(limit: 1)
        let (harness, uploader) = try heldUploads(gate: WorkGate(limit: 1), uploadGate: uploads)
        uploader.answer()
        try EsclopSettings.uploadAutomatically.set(["dropZone"], in: harness.settings.store)
        await uploads.acquire()
        let report = await harness.model.run(harness.job(harness.temp.file("quiet.png"), origin: .dropZone, showUI: false))
        let result = try #require(report.results.first)
        try #require(await queued(1, at: uploads))
        #expect(harness.model.uploadsUnderWay.count == 1)
        #expect(await harness.model.restore(result))
        await uploads.release()
        #expect(await eventually { harness.model.uploadsUnderWay.isEmpty })
        #expect(uploader.started.isEmpty)
    }

    /// While the copy for a result's own upload is being made, which takes its time from another
    /// disk: Stop, dismissing the card and Undo from any window keep it here.
    @Test(arguments: ["stop", "dismiss", "restore"]) func aSlowCopyCanStillBeStopped(way: String) async throws {
        let (harness, uploader) = try heldUploads(gate: WorkGate(limit: 1), uploadGate: WorkGate(limit: 1))
        uploader.answer()
        let model = harness.model, file = harness.temp.file("slow \(way).png"), original = try Data(contentsOf: file)
        try EsclopSettings.uploadAutomatically.set(["dropZone"], in: harness.settings.store)
        let copying = WorkGate(limit: 1)
        await copying.acquire()
        model.copyForUpload = { file, version in
            let copy = await UploadCopy.make(of: file, version: version)
            await copying.acquire()
            await copying.release()
            return copy
        }
        let report = await model.run(harness.job(file, origin: .dropZone))
        let result = try #require(report.results.first), card = try #require(model.cards.last)
        try #require(await queued(1, at: copying))
        #expect(!card.isWorking && model.uploadsUnderWay.count == 1)
        switch way {
        case "stop":
            #expect(card.presentation.actions.contains(.cancelUpload))
            model.perform(.cancelUpload, on: card)
        case "dismiss": model.perform(.dismiss, on: card)
        default:
            let originals = OriginalsModel(app: model)
            await originals.load()
            await originals.restore(originals.items)
            #expect(try Data(contentsOf: file) == original)
        }
        await copying.release()
        #expect(await eventually { model.uploadsUnderWay.isEmpty })
        #expect(uploader.started.isEmpty && copies(named: file.lastPathComponent).isEmpty)
        #expect(model.recent.contains { $0.id == result.id } == (way != "restore"))
        #expect(FileManager.default.fileExists(atPath: file.path))
    }

    /// Undo counts from the click: an upload whose turn comes while a large original is still being
    /// copied back, or while others of the selection are, does not go.
    @Test(arguments: ["card", "row", "quiet", "all", "originals"]) func undoStopsUploadsAtOnce(way: String) async throws {
        let uploads = WorkGate(limit: 1), copying = WorkGate(limit: 1)
        let (harness, uploader) = try heldUploads(gate: WorkGate(limit: 1), uploadGate: uploads)
        uploader.answer()
        let model = harness.model
        try EsclopSettings.uploadAutomatically.set(["dropZone"], in: harness.settings.store)
        await uploads.acquire()
        await copying.acquire()
        let batch = way == "row" || way == "all" ? model.openBatch(origin: .dropZone) : nil
        var results: [OptimisationResult] = []
        for index in 0 ..< (way == "all" || way == "originals" ? 2 : 1) {
            results += await model.run(harness.job(harness.temp.file("undo \(way) \(index).png"), origin: .dropZone, showUI: way != "quiet"), batch: batch).results
        }
        try #require(await queued(results.count, at: uploads))
        model.restoreBackup = { service, result in
            await copying.acquire()
            await copying.release()
            return try await service.restoreBackup(of: result, deleteBackup: false)
        }
        let undo = Task {
            switch way {
            case "row": await model.restore(batch!.rows[0])
            case "all": await model.restoreAll(batch!)
            case "originals": _ = await model.restore(results)
            default: _ = await model.restore(results[0])
            }
        }
        try #require(await queued(1, at: copying))
        await uploads.release()
        #expect(await eventually { model.uploadsUnderWay.isEmpty })
        await copying.release()
        await undo.value
        #expect(results.allSatisfy(model.isRestored) && model.undoIDs.isEmpty)
        #expect(uploader.started.isEmpty)
    }

    /// Harder on a copied result: what it makes goes up on its own only when its original is the file
    /// the result was made from. Any other is still worked on.
    @Test(arguments: ["as it was", "replaced", "unknown", "in memory", "replaced in memory", "replaced while the log is read"])
    func harderKnowsTheOriginalOfAnOldResult(way: String) async throws {
        let (harness, uploader) = try heldUploads(gate: WorkGate(limit: 1), uploadGate: WorkGate(limit: 1))
        uploader.answer()
        let model = harness.model, log = model.service.results, source = harness.temp.file("old.png")
        var job = harness.job(source)
        job.request.location = .sameFolder
        let made = try #require(await model.run(job).results.first)
        try #require(made.backup == nil && made.output != source)
        model.cards.forEach(model.dismiss)
        if way == "unknown" {
            // As 0.2.3 wrote it.
            var old = made
            old.id = UUID()
            old.madeFrom = nil
            log.append([old], withdrawing: [made])
        }
        try EsclopSettings.uploadAutomatically.set(["clipboard"], in: harness.settings.store)
        model.writeClipboard(files: [made.output])
        try #require(await eventually { Clipboard.isOwnWrite(harness.pasteboard) })
        await harness.clipboardSettles()
        if !way.hasSuffix("in memory") { model.forget(made) }
        // The same size, and older than the run.
        @Sendable func replace() throws {
            try Data(repeating: 0x55, count: 100_000).write(to: source, options: .atomic)
            try FileManager.default.setAttributes([.modificationDate: made.startedAt.addingTimeInterval(-1000)], ofItemAtPath: source.path)
        }
        let requests = harness.requests.requests.count
        if way == "replaced while the log is read" {
            let lock = open(log.url.path + ".lock", O_RDWR)
            try #require(lock >= 0 && flock(lock, LOCK_EX) == 0)
            log.append([], withdrawing: [OptimisationResult(source: source, output: source, kind: .image, bytesBefore: 1, bytesAfter: 1, startedAt: Date(), finishedAt: Date())], wait: false)
            // On a thread of its own: other tests can wait for the log's queue on every shared one.
            let engine = harness.requests, swapped = OSAllocatedUnfairLock(initialState: false)
            Thread.detachNewThread {
                Thread.sleep(forTimeInterval: 0.2)
                let waits = engine.requests.count == requests
                swapped.withLock { $0 = waits && (try? replace()) != nil }
                flock(lock, LOCK_UN)
                close(lock)
            }
            await model.optimiseClipboard(aggressive: true)
            #expect(swapped.withLock { $0 })
        } else {
            if way.hasPrefix("replaced") { try replace() }
            await model.optimiseClipboard(aggressive: true)
        }
        #expect(await eventually { model.activeFiles == 0 && !model.cards.isEmpty && model.cards.allSatisfy { !$0.isWorking } && model.uploadsUnderWay.isEmpty })
        #expect(harness.requests.requests.count == requests + 1 && model.cards.first?.result != nil)
        #expect(uploader.started.count == (way == "as it was" || way == "in memory" ? 1 : 0))
    }

    /// Another run of a result whose original was replaced stays here, however it starts: from its
    /// card, from Recent or the log, by Harder twice, and for copied pixels too.
    @Test(arguments: ["card", "batch", "reopened", "from the log", "twice", "pixels"]) func aReplacedOriginalStaysHere(way: String) async throws {
        let (harness, uploader) = try heldUploads(gate: WorkGate(limit: 1), uploadGate: WorkGate(limit: 1))
        uploader.answer()
        let model = harness.model
        let source = way == "pixels" ? try #require(try Clipboard.materialise(.image(pngData(), .png)).first) : harness.temp.file("replaced.png")
        defer { if way == "pixels" { try? FileManager.default.removeItem(at: source.deletingLastPathComponent()) } }
        let batch = way == "batch" ? model.openBatch(origin: .clipboard) : nil
        let made = try #require(await model.run(harness.job(source, origin: .clipboard, location: .sameFolder), batch: batch).results.first)
        try #require(made.backup == nil && made.madeFrom == FileVersion(source) && AppModel.isCopiedImage(source) == (way == "pixels"))
        try EsclopSettings.uploadAutomatically.set(["clipboard"], in: harness.settings.store)
        try Data(repeating: 0x55, count: 120_000).write(to: source, options: .atomic)
        func over(_ requests: Int) async -> Bool {
            await eventually { harness.requests.requests.count == requests && model.activeFiles == 0 && model.cards.allSatisfy { !$0.isWorking } && model.uploadsUnderWay.isEmpty }
        }
        func harder(on file: URL) async throws {
            model.writeClipboard(files: [file])
            try #require(await eventually { Clipboard.isOwnWrite(harness.pasteboard) && harness.pasteboard.string(forType: .string) == file.path })
            await harness.clipboardSettles()
            await model.optimiseClipboard(aggressive: true)
        }
        if way == "card" {
            model.reprocess(try #require(model.cards.first), choice: OptimiseChoice(compression: .aggressive))
            #expect(await over(2))
        } else if let batch {
            await model.rerun(batch.rows, compression: .aggressive)
            #expect(await over(2))
        } else {
            try await harder(on: made.output)
            #expect(await over(2))
            let second = try #require(model.recent.first)
            try #require(second.id != made.id && uploader.started.isEmpty)
            if way == "twice" {
                try await harder(on: second.output)
                #expect(await over(3))
            } else if way != "pixels" {
                model.cards.forEach(model.dismiss)
                let again = way == "reopened" ? second : try #require(model.service.results.recent(limit: 1).first)
                model.reprocess(model.show(again), choice: OptimiseChoice(compression: .adaptive))
                #expect(await over(3))
            }
        }
        #expect(uploader.started.isEmpty)
        #expect(model.recent.first?.staysHere == true)
    }

    /// Harder on a file L'Esclop left as it was: uploaded on its own only as the log knows it.
    @Test(arguments: ["as it was", "replaced", "cleared"]) func harderOnAnUntouchedFile(way: String) async throws {
        let (harness, uploader) = try heldUploads(gate: WorkGate(limit: 1), uploadGate: WorkGate(limit: 1))
        uploader.answer()
        let model = harness.model, file = harness.temp.file("untouched.png")
        try model.service.context.pipelines.save(PipelineParser.parse("if(regex: \"^never$\") -> optimise", name: "Filter"))
        var job = harness.job(file)
        job.operation = .pipeline("Filter")
        let left = try #require(await model.run(job).results.first)
        try #require(left.backup == nil && left.output == file)
        try EsclopSettings.uploadAutomatically.set(["clipboard"], in: harness.settings.store)
        model.writeClipboard(files: [file])
        try #require(await eventually { Clipboard.isOwnWrite(harness.pasteboard) })
        await harness.clipboardSettles()
        if way == "replaced" { try Data(repeating: 0x55, count: 100_000).write(to: file, options: .atomic) }
        if way == "cleared" { model.clearRecent() }
        await model.optimiseClipboard(aggressive: true)
        #expect(await eventually { harness.requests.requests.count == 1 && model.activeFiles == 0 && model.uploadsUnderWay.isEmpty })
        #expect(uploader.started.count == (way == "as it was" ? 1 : 0))
    }

    /// Convert and keep both, or a workflow, from a card whose original was replaced: what they make
    /// is no better known.
    @Test(arguments: ["keep both", "keep both, first", "workflow"]) func whatACardMakesStaysHereToo(way: String) async throws {
        let harness = Harness(), model = harness.model, file = harness.temp.file("replaced.png")
        let made = try #require(await model.run(harness.job(file, location: .sameFolder)).results.first)
        let card = try #require(model.cards.first)
        try Data(repeating: 0x55, count: 120_000).write(to: file, options: .atomic)
        if way != "keep both, first" {
            model.reprocess(card, choice: OptimiseChoice(compression: .aggressive))
            #expect(await eventually { model.recent.first?.id != made.id && !card.isWorking && card.staysHere == true })
        }
        let last = model.recent.first?.id
        if way == "workflow" {
            try model.service.context.pipelines.save(PipelineParser.parse("copy(to: \"%f-copy.png\")", name: "Copy"))
            model.runPipeline("Copy", on: card)
        } else {
            model.convertKeepingBoth(card, to: .webp)
        }
        #expect(await eventually { model.recent.first?.id != last && model.activeFiles == 0 })
        #expect(model.recent.first?.staysHere == true)
    }

    /// Whatever starts from an earlier result, another file in its place is worked on and stays here:
    /// at the click, while the job waits, and after an earlier picture of the same name.
    @Test(arguments: [
        "same name, undone", "same name, copied before", "clipboard workflow", "restored card", "unchanged card",
        "unchanged row", "queued copy", "card workflow",
    ]) func anotherFileInItsPlaceStaysHere(way: String) async throws {
        let gate = WorkGate(limit: 1)
        let (harness, uploader) = try heldUploads(gate: gate, uploadGate: WorkGate(limit: 1))
        uploader.answer()
        let model = harness.model, file = harness.temp.png("known.png")
        let copied = try PipelineParser.parse("copy(to: \"%f-copy.png\")", name: "Copy")
        try model.service.context.pipelines.save(copied)
        func other() throws { try pngData(width: 211, height: 177).write(to: file, options: .atomic) }
        func copy(_ file: URL) async throws {
            model.writeClipboard(files: [file])
            try #require(await eventually { Clipboard.isOwnWrite(harness.pasteboard) && harness.pasteboard.string(forType: .string) == file.path })
            await harness.clipboardSettles()
        }
        let batch = way == "unchanged row" ? model.openBatch(origin: .dropZone) : nil
        var job = harness.job(file)
        if way.hasPrefix("unchanged") {
            harness.fitRefusal.error = .alreadySmaller
            job.operation = .fit(underBytes: 1_000_000)
        } else if way == "clipboard workflow" || way == "card workflow" {
            job.operation = .pipeline("Copy")
        }
        let first = await model.run(job, batch: batch).results.first
        harness.fitRefusal.error = nil
        let card = model.cards.first
        try EsclopSettings.uploadAutomatically.set(["clipboard", "dropZone"], in: harness.settings.store)
        var done = harness.requests.requests.count, last = first?.id
        switch way {
        case "same name, undone", "same name, copied before":
            if way == "same name, copied before" { try await copy(file) }
            try other()
            try EsclopSettings.uploadAutomatically.set([], in: harness.settings.store)
            let second = try #require(await model.run(harness.job(file)).results.first)
            try EsclopSettings.uploadAutomatically.set(["clipboard"], in: harness.settings.store)
            (done, last) = (harness.requests.requests.count, second.id)
            if way == "same name, undone" {
                try await copy(file)
                try #require(await model.restore(second))
                await harness.clipboardSettles()
            }
            await model.optimiseClipboard(aggressive: true)
        case "clipboard workflow":
            let output = try #require(first?.output)
            try await copy(output)
            try pngData(width: 211, height: 177).write(to: output, options: .atomic)
            await model.optimiseClipboard(aggressive: false, pipeline: copied)
        case "restored card":
            try #require(await model.restore(try #require(first)))
            try other()
            model.downscale(try #require(card), to: 0.5)
        case "unchanged card":
            try other()
            model.downscale(try #require(card), to: 0.5)
        case "unchanged row":
            try other()
            await model.rerun(try #require(batch).rows, compression: .aggressive)
        case "queued copy":
            await gate.acquire()
            model.convertKeepingBoth(try #require(card), to: .webp)
            try #require(await queued(1, at: gate))
            // The original it reads is the backup.
            try other()
            try pngData(width: 211, height: 177).write(to: try #require(first?.backup), options: .atomic)
            await gate.release()
        default:
            try pngData(width: 211, height: 177).write(to: try #require(first?.output), options: .atomic)
            model.runPipeline("Copy", on: try #require(card))
        }
        #expect(await eventually {
            (harness.requests.requests.count > done || way.hasSuffix("workflow")) && model.activeFiles == 0
                && model.recent.first.map { $0.id != first?.id && $0.id != last } == true && model.uploadsUnderWay.isEmpty
        })
        #expect(uploader.started.isEmpty)
        #expect(model.recent.first?.staysHere == true)
    }

    /// Another file in the place of a backup: what starts from it is worked on and stays here. Undo
    /// puts it back as before.
    @Test(arguments: ["harder", "card", "row", "undone card", "undone row", "undone from Recent", "keep both"]) func anotherBackupStaysHere(way: String) async throws {
        let (harness, uploader) = try heldUploads(gate: WorkGate(limit: 1), uploadGate: WorkGate(limit: 1))
        uploader.answer()
        let model = harness.model, file = harness.temp.png("known.png"), other = pngData(width: 211, height: 177)
        let batch = way.hasSuffix("row") ? model.openBatch(origin: .dropZone) : nil
        let first = try #require(await model.run(harness.job(file), batch: batch).results.first)
        try other.write(to: try #require(first.backup), options: .atomic)
        try EsclopSettings.uploadAutomatically.set(["clipboard", "dropZone"], in: harness.settings.store)
        if way == "harder" {
            model.writeClipboard(files: [file])
            try #require(await eventually { Clipboard.isOwnWrite(harness.pasteboard) })
            await harness.clipboardSettles()
            await model.optimiseClipboard(aggressive: true)
        } else if let batch {
            if way == "undone row" {
                await model.restore(try #require(batch.rows.first))
                #expect(try Data(contentsOf: file) == other)
            }
            await model.rerun(batch.rows, compression: .aggressive)
        } else if way == "keep both" {
            model.convertKeepingBoth(try #require(model.cards.first), to: .webp)
        } else {
            if way == "undone from Recent" { model.cards.forEach(model.dismiss) }
            if way != "card" {
                try #require(await model.restore(first))
                #expect(try Data(contentsOf: file) == other)
            }
            model.downscale(try #require(model.cards.first), to: 0.5)
        }
        #expect(await eventually { harness.requests.requests.count == 2 && model.activeFiles == 0 && model.uploadsUnderWay.isEmpty })
        #expect(uploader.started.isEmpty)
        #expect(model.recent.first.map { $0.id != first.id && $0.staysHere == true } == true)
    }

    /// The same while the restore before a re-run is still ending: its card dismissed, or the real
    /// backup back in its place.
    @Test(arguments: ["dismissed", "given back"]) func anotherBackupStaysHereToTheEnd(way: String) async throws {
        let (harness, uploader) = try heldUploads(gate: WorkGate(limit: 1), uploadGate: WorkGate(limit: 1))
        uploader.answer()
        let model = harness.model, file = harness.temp.png("known.png"), saved = harness.temp.url.appendingPathComponent("saved.png")
        let first = try #require(await model.run(harness.job(file)).results.first)
        let backup = try #require(first.backup), card = try #require(model.cards.first), ending = WorkGate(limit: 1)
        try FileManager.default.moveItem(at: backup, to: saved)
        try pngData(width: 211, height: 177).write(to: backup)
        try EsclopSettings.uploadAutomatically.set(["dropZone"], in: harness.settings.store)
        await ending.acquire()
        model.restoreBackup = { service, result in
            let outcome = try await service.restoreBackup(of: result, deleteBackup: false)
            await ending.acquire()
            await ending.release()
            return outcome
        }
        model.downscale(card, to: 0.5)
        try #require(await queued(1, at: ending))
        if way == "dismissed" { model.dismiss(card) } else { try #require(rename(saved.path, backup.path) == 0) }
        await ending.release()
        #expect(await eventually { harness.requests.requests.count == 2 && model.activeFiles == 0 && model.uploadsUnderWay.isEmpty })
        #expect(uploader.started.isEmpty)
        #expect(model.recent.first?.staysHere == true)
    }

    /// Automatic uploads turned on between the drop or the hotkey and the job's start: what goes up
    /// is still the file as it was dropped or copied.
    @Test(arguments: ["drop", "workflow drop", "workflow drop, originals kept"], [true, false]) func uploadsTurnedOnAfterTheDrop(way: String, replaced: Bool) async throws {
        let (harness, uploader) = try heldUploads(gate: WorkGate(limit: 1), uploadGate: WorkGate(limit: 1))
        uploader.answer()
        let model = harness.model, file = harness.temp.png("dropped.png"), other = pngData(width: 211, height: 177)
        try model.service.context.pipelines.save(PipelineParser.parse("copy(to: \"shown.png\")", name: "Show"))
        if way == "drop" {
            model.optimiseDropped([file], harder: false)
        } else {
            model.runPresetZone("Show", on: [file], keepOriginals: way.hasSuffix("kept"))
        }
        if replaced { try other.write(to: file, options: .atomic) }
        try EsclopSettings.uploadAutomatically.set(["dropZone"], in: harness.settings.store)
        #expect(await eventually { !model.cards.isEmpty && model.cards.allSatisfy { !$0.isWorking } && model.activeFiles == 0 && model.uploadsUnderWay.isEmpty })
        #expect(uploader.started.count == (replaced ? 0 : 1))
    }

    /// The copy an agent's workflow runs on, saved over by someone while the job waits: without the
    /// permission to overwrite, it stays as they left it, though nothing is uploaded.
    @Test(arguments: [true, false]) func anAgentsCopySavedOverMeanwhileIsLeftAlone(edited: Bool) async throws {
        let gate = WorkGate(limit: 1)
        let (harness, _) = try heldUploads(gate: gate, uploadGate: WorkGate(limit: 1))
        let model = harness.model, file = harness.temp.png("mine.png"), other = pngData(width: 211, height: 177)
        try model.service.context.pipelines.save(PipelineParser.parse("rename(to: \"moved.png\")", name: "Move"))
        let ports = IPCPorts(prefix: "dev.esclop.app-tests.\(UUID().uuidString.prefix(8))")
        let server = AppServer(handler: AppIPCHandler(model: model) {}, ports: ports)
        try server.start()
        defer { server.stop() }
        var context = model.service.context
        (context.origin, context.useApp, context.app) = (.mcp, true, AppClient(ports: ports, replyTimeout: 30))
        var job = harness.job(file, origin: .mcp, location: .sameFolder)
        job.operation = .pipeline("Move")
        await gate.acquire()
        let running = Task { [context, job] in try await EsclopService(context).perform(job) }
        try #require(await queued(1, at: gate))
        let copy = try #require(model.cards.first).source
        try #require(copy.lastPathComponent != file.lastPathComponent)
        if edited { try other.write(to: copy, options: .atomic) }
        await gate.release()
        let report = try await running.value
        #expect(report.failures.count == (edited ? 1 : 0))
        #expect(FileManager.default.fileExists(atPath: copy.path) == edited)
        if edited { #expect(try Data(contentsOf: copy) == other) }
    }

    /// Try Again on a row of an agent's batch: with the permissions as they are at the click, and for
    /// the file as it is then.
    @Test(arguments: ["as before", "overwriting off", "uploads off", "edited meanwhile"]) func anAgentsRowTriedAgain(way: String) async throws {
        let gate = WorkGate(limit: 1)
        let (harness, uploader) = try heldUploads(gate: gate, uploadGate: WorkGate(limit: 1))
        let model = harness.model, file = harness.temp.png("mine.png"), other = pngData(width: 211, height: 177), fm = FileManager.default
        let taken = harness.temp.url.appendingPathComponent("moved.png")
        try EsclopSettings.allowOverwriteOriginals.set(true, in: harness.settings.store)
        try EsclopSettings.allowUploads.set(true, in: harness.settings.store)
        uploader.answer(failing: true)
        try fm.createDirectory(at: taken, withIntermediateDirectories: false)
        try model.service.context.pipelines.save(PipelineParser.parse(way == "uploads off" ? "upload(to: \"Fake\")" : "rename(to: \"moved.png\")", name: "Try"))
        var job = harness.job(file, origin: .mcp, location: .sameFolder)
        job.operation = .pipeline("Try")
        let batch = model.openBatch(origin: .mcp)
        try #require(await model.run(job, batch: batch).failures.count == 1)
        let row = try #require(batch.rows.first), sent = uploader.started.count
        uploader.answer()
        try fm.removeItem(at: taken)
        if way != "edited meanwhile" { try other.write(to: taken) }
        if way == "overwriting off" { try EsclopSettings.allowOverwriteOriginals.set(false, in: harness.settings.store) }
        if way == "uploads off" { try EsclopSettings.allowUploads.set(false, in: harness.settings.store) }
        await gate.acquire()
        row.retry()
        if way == "edited meanwhile" {
            try #require(await queued(1, at: gate))
            try other.write(to: file, options: .atomic)
        }
        await gate.release()
        try #require(await eventually { row.isFinished && model.activeFiles == 0 })
        #expect(uploader.started.count == sent)
        #expect(fm.fileExists(atPath: file.path) == (way != "as before"))
        switch way {
        case "as before": #expect(try Data(contentsOf: taken) != other)
        case "edited meanwhile": #expect(try Data(contentsOf: file) == other)
        default: #expect(try Data(contentsOf: taken) == other)
        }
    }

    /// An agent's workflow started on the original itself, overwriting turned off since: Try Again
    /// leaves the original alone, on a card and on a row. A copy made for the agent may still run.
    @Test(arguments: ["card", "row"], [true, false]) func anAgentsWorkflowOnTheOriginalTriedAgain(way: String, onCopy: Bool) async throws {
        let (harness, _) = try heldUploads(gate: WorkGate(limit: 1), uploadGate: WorkGate(limit: 1))
        let model = harness.model, file = harness.temp.png("mine.png"), fm = FileManager.default
        let taken = harness.temp.url.appendingPathComponent("moved.png")
        try EsclopSettings.allowOverwriteOriginals.set(!onCopy, in: harness.settings.store)
        try fm.createDirectory(at: taken, withIntermediateDirectories: false)
        try model.service.context.pipelines.save(PipelineParser.parse("rename(to: \"moved.png\")", name: "Try"))
        let ports = IPCPorts(prefix: "dev.esclop.app-tests.\(UUID().uuidString.prefix(8))")
        let server = AppServer(handler: AppIPCHandler(model: model) {}, ports: ports)
        try server.start()
        defer { server.stop() }
        var context = model.service.context
        (context.origin, context.useApp, context.app) = (.mcp, true, AppClient(ports: ports, replyTimeout: 30))
        var job = harness.job(file, origin: .mcp, location: .sameFolder)
        job.operation = .pipeline("Try")
        if way == "row" {
            try EsclopSettings.batchWindowFrom.set(2, in: harness.settings.store)
            job.request.sources.append(harness.temp.png("second.png"))
        }
        try #require(await EsclopService(context).perform(job).failures.count == job.request.sources.count)
        try fm.removeItem(at: taken)
        try EsclopSettings.allowOverwriteOriginals.set(false, in: harness.settings.store)
        if way == "row" { try #require(model.batch?.rows.first).retry() } else { try #require(model.cards.first).retry?() }
        #expect(await eventually { model.activeFiles == 0 && (way == "row" ? model.batch?.rows.first?.isFinished == true : model.cards.last?.isWorking == false) && fm.fileExists(atPath: taken.path) == onCopy })
        #expect(fm.fileExists(atPath: file.path))
        // Refused, it can be tried again.
        if !onCopy { #expect(way == "row" ? model.batch?.rows.first?.canRetry == true : model.cards.first?.failure != nil) }
    }

    /// A selection's new choice refused by the permissions is what Try Again runs, not the workflow
    /// or upload that came before it.
    @Test(arguments: [true, false]) func aRefusedChoiceIsTheOneTriedAgain(workflow: Bool) async throws {
        let (harness, uploader) = try heldUploads(gate: WorkGate(limit: 1), uploadGate: WorkGate(limit: 1))
        uploader.answer()
        let model = harness.model, file = harness.temp.png("mine.png")
        try EsclopSettings.allowOverwriteOriginals.set(true, in: harness.settings.store)
        try EsclopSettings.allowUploads.set(true, in: harness.settings.store)
        try model.service.context.pipelines.save(PipelineParser.parse("upload(to: \"Fake\")", name: "Send"))
        var job = harness.job(file, origin: .mcp, location: .inPlace)
        job.operation = workflow ? .pipeline("Send") : .upload(target: "Fake")
        let batch = model.openBatch(origin: .mcp)
        try #require(await model.run(job, batch: batch).failures.isEmpty)
        let row = try #require(batch.rows.first)
        try #require(uploader.started.count == 1)
        try EsclopSettings.allowOverwriteOriginals.set(false, in: harness.settings.store)
        await model.rerun([row], as: .jpeg)
        try #require(row.isFinished && row.canRetry && harness.requests.requests.isEmpty)
        try EsclopSettings.allowOverwriteOriginals.set(true, in: harness.settings.store)
        row.retry()
        #expect(await eventually { row.isFinished && harness.requests.requests.count == 1 })
        #expect(harness.requests.requests.last?.format == .jpeg)
        #expect(uploader.started.count == 1)
    }

    /// A row whose workflow got its upload step since: the link does not replace a newer copy.
    @Test func aRetrysLinkLeavesANewerCopy() async throws {
        let (harness, uploader) = try heldUploads(gate: WorkGate(limit: 1), uploadGate: WorkGate(limit: 1))
        let model = harness.model, file = harness.temp.png("mine.png"), store = model.service.context.pipelines
        try FileManager.default.createDirectory(at: harness.temp.url.appendingPathComponent("taken.png"), withIntermediateDirectories: false)
        try store.save(PipelineParser.parse("rename(to: \"taken.png\")", name: "Later"))
        var job = harness.job(file)
        job.operation = .pipeline("Later")
        let batch = model.openBatch(origin: .dropZone)
        try #require(await model.run(job, batch: batch).failures.count == 1)
        try store.save(PipelineParser.parse("upload(to: \"Fake\")", name: "Later"), overwrite: true)
        let row = try #require(batch.rows.first)
        row.retry()
        try #require(await eventually { uploader.active == 1 })
        harness.pasteboard.clearContents()
        harness.pasteboard.setString("newer", forType: .string)
        uploader.answer()
        try #require(await eventually { row.isFinished && model.activeFiles == 0 })
        await harness.clipboardSettles()
        #expect(harness.pasteboard.string(forType: .string) == "newer")
    }

    /// A batch another one replaced goes away with its rows.
    @Test(arguments: [RequestOrigin.dropZone, .mcp]) func aReplacedBatchIsLetGo(origin: RequestOrigin) async throws {
        let harness = Harness(), model = harness.model
        weak var old: Batch?
        do {
            let batch = model.openBatch(origin: origin)
            old = batch
            await model.run(harness.job(harness.temp.png("a.png"), origin: origin, location: .sameFolder), batch: batch)
        }
        _ = model.openBatch(origin: origin)
        await harness.clipboardSettles()
        #expect(await eventually { old == nil })
    }

    /// What an earlier version may have stored: an agent's results never go up on their own.
    @Test func anAgentsResultNeverGoesUpOnItsOwn() async throws {
        let (harness, uploader) = try heldUploads(gate: WorkGate(limit: 1), uploadGate: WorkGate(limit: 1))
        uploader.answer()
        #expect(throws: EsclopError.self) { try EsclopSettings.uploadAutomatically.set(["mcp"], in: harness.settings.store) }
        harness.settings.store.defaults.set(["mcp"], forKey: EsclopSettings.uploadAutomatically.key)
        try #require(EsclopSettings.uploadAutomatically.value(in: harness.settings.store) == ["mcp"])
        try #require(await harness.model.run(harness.job(harness.temp.png("mine.png"), origin: .mcp, location: .sameFolder)).results.count == 1)
        #expect(await eventually { harness.model.uploadsUnderWay.isEmpty })
        #expect(uploader.started.isEmpty)
    }

    /// An upload app that could not be started leaves no copy behind.
    @Test func aFailedHandOverLeavesNoCopy() async throws {
        struct Failing: CommandRunner {
            func run(_: URL, _: [String], environment _: [String: String]?, input _: Data?) async throws -> CommandOutput { throw EsclopError.cancelled }
        }
        let harness = Harness(), file = harness.temp.png("cli-\(UUID().uuidString).png")
        await #expect(throws: EsclopError.self) {
            try await CommandLinePipelineHost(commands: Failing()).perform(.open(app: "Dropshare"), file: file, options: PipelineRunOptions())
        }
        let folders = (try? FileManager.default.contentsOfDirectory(at: UploadCopy.handedOver, includingPropertiesForKeys: nil)) ?? []
        #expect(!folders.contains { FileManager.default.fileExists(atPath: $0.appendingPathComponent(file.lastPathComponent).path) })
    }

    /// The copy an upload waits with is sent only as it was made.
    @Test func anotherFileInAnUploadCopysPlaceIsNotSent() async throws {
        let gate = WorkGate(limit: 1)
        let (harness, uploader) = try heldUploads(gate: WorkGate(limit: 1), uploadGate: gate)
        uploader.answer()
        let model = harness.model, folder = harness.temp.url.appendingPathComponent("uploads")
        model.copyForUpload = { await UploadCopy.make(of: $0, version: $1, in: folder) }
        try EsclopSettings.uploadAutomatically.set(["dropZone"], in: harness.settings.store)
        await gate.acquire()
        await model.run(harness.job(harness.temp.png("sent.png")))
        try #require(await queued(1, at: gate))
        let copy = try #require(FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).first).appendingPathComponent("sent.png")
        try pngData(width: 211, height: 177).write(to: copy, options: .atomic)
        await gate.release()
        #expect(await eventually { model.uploadsUnderWay.isEmpty })
        #expect(uploader.started.isEmpty)
    }

    /// Pixels L'Esclop put on the clipboard do not say which file they came from.
    @Test(arguments: ["harder", "clipboard workflow"]) func itsOwnPixelsStayHere(way: String) async throws {
        let (harness, uploader) = try heldUploads(gate: WorkGate(limit: 1), uploadGate: WorkGate(limit: 1))
        uploader.answer()
        let model = harness.model
        try EsclopSettings.uploadAutomatically.set(["clipboard"], in: harness.settings.store)
        await model.copyToClipboard(imageData: pngData(width: 211, height: 177), type: .png)
        let copied = try PipelineParser.parse("copy(to: \"%f-copy.png\")", name: "Copy")
        await model.optimiseClipboard(aggressive: way == "harder", pipeline: way == "harder" ? nil : copied)
        #expect(await eventually { model.recent.count == 1 && model.activeFiles == 0 && model.uploadsUnderWay.isEmpty })
        #expect(uploader.started.isEmpty)
        #expect(model.recent.first?.staysHere == true)
    }

    /// The copy a clipboard workflow runs on is known as it was made: another file in its place
    /// stays here, also by Try Again and by what runs on its result later.
    @Test(arguments: ["try again", "later run"]) func anotherWorkingCopyStaysHere(way: String) async throws {
        let gate = WorkGate(limit: 1)
        let (harness, uploader) = try heldUploads(gate: gate, uploadGate: WorkGate(limit: 1))
        uploader.answer()
        let model = harness.model, file = harness.temp.png("known.png")
        let copied = try PipelineParser.parse("copy(to: \"%f-copy.png\")", name: "Copy")
        try model.service.context.pipelines.save(copied)
        await model.run(harness.job(file))
        model.writeClipboard(files: [file])
        try #require(await eventually { Clipboard.isOwnWrite(harness.pasteboard) })
        await harness.clipboardSettles()
        let uploads = way == "try again" ? ["clipboard"] : []
        try EsclopSettings.uploadAutomatically.set(uploads, in: harness.settings.store)
        await gate.acquire()
        await model.optimiseClipboard(aggressive: false, pipeline: copied)
        try #require(await queued(1, at: gate))
        let card = try #require(model.cards.last)
        try #require(card.source != file)
        try pngData(width: 211, height: 177).write(to: card.source, options: .atomic)
        await gate.release()
        try #require(await eventually { model.activeFiles == 0 && !card.isWorking })
        if way == "try again" {
            try #require(card.failure != nil)
            card.retry?()
        }
        #expect(await eventually { model.activeFiles == 0 && model.recent.count == 2 && model.uploadsUnderWay.isEmpty })
        #expect(uploader.started.isEmpty)
        #expect(model.recent.first?.staysHere == true)
    }

    /// The same runs with nothing replaced go up as always.
    @Test(arguments: ["harder", "clipboard workflow", "restored card", "unchanged card", "unchanged row"]) func aKnownFileStillGoesUp(way: String) async throws {
        let (harness, uploader) = try heldUploads(gate: WorkGate(limit: 1), uploadGate: WorkGate(limit: 1))
        uploader.answer()
        let model = harness.model, file = harness.temp.png("known.png")
        let batch = way == "unchanged row" ? model.openBatch(origin: .dropZone) : nil
        var job = harness.job(file)
        if way.hasPrefix("unchanged") {
            harness.fitRefusal.error = .alreadySmaller
            job.operation = .fit(underBytes: 1_000_000)
        }
        let first = await model.run(job, batch: batch).results.first
        harness.fitRefusal.error = nil
        try EsclopSettings.uploadAutomatically.set(["clipboard", "dropZone"], in: harness.settings.store)
        if way == "harder" || way == "clipboard workflow" {
            model.writeClipboard(files: [file])
            try #require(await eventually { Clipboard.isOwnWrite(harness.pasteboard) })
            await harness.clipboardSettles()
            let copied = try PipelineParser.parse("copy(to: \"%f-copy.png\")", name: "Copy")
            await model.optimiseClipboard(aggressive: way == "harder", pipeline: way == "harder" ? nil : copied)
        } else if let batch {
            await model.rerun(batch.rows, compression: .aggressive)
        } else {
            if way == "restored card" { try #require(await model.restore(try #require(first))) }
            model.downscale(try #require(model.cards.first), to: 0.5)
        }
        #expect(await eventually { uploader.started.count == 1 && model.activeFiles == 0 && model.uploadsUnderWay.isEmpty })
    }

    /// A folder that took a card's file's name goes to no upload app.
    @Test func aFolderIsNotHandedOver() async throws {
        let harness = Harness(), model = harness.model, file = harness.temp.file("card.png"), fm = FileManager.default
        await model.run(harness.job(file))
        let card = try #require(model.cards.first)
        try fm.removeItem(at: file)
        try fm.createDirectory(at: file, withIntermediateDirectories: true)
        try Data([1]).write(to: file.appendingPathComponent("private.txt"))
        var given: [URL] = []
        model.openWithApp = { file, _ in given.append(file) }
        let count = model.cards.count
        model.open(card, with: URL(fileURLWithPath: "/Applications/Dropshare.app"))
        #expect(await eventually { model.cards.count > count }, "a notice says so")
        #expect(given.isEmpty)
    }

    /// Stopped or undone at the very end, before the result shows: nothing goes up, and what was
    /// undone does not come back.
    @Test(arguments: [false, true]) func aJobStoppedAsItEndsUploadsNothing(restored: Bool) async throws {
        let (harness, uploader) = try heldUploads(gate: WorkGate(limit: 1), uploadGate: WorkGate(limit: 1))
        uploader.answer()
        let model = harness.model, file = harness.temp.file("late.png")
        try EsclopSettings.uploadAutomatically.set(["dropZone"], in: harness.settings.store)
        let batch = model.openBatch(origin: .dropZone), backups = model.service.context.locations.backups
        // Right after the engine, while the app waits for it.
        harness.afterwards.edit { _ in
            DispatchQueue.main.sync { MainActor.assumeIsolated {
                guard restored else { return batch.cancelAll() }
                // As Originals does, which knows a result by its backup's folder.
                let folders = (try? FileManager.default.contentsOfDirectory(atPath: backups.path)) ?? []
                model.restoredIDs.formUnion(folders.compactMap { UUID(uuidString: $0) })
            } }
        }
        await model.run(harness.job(file, origin: .dropZone), batch: batch)
        #expect(await eventually { model.uploadsUnderWay.isEmpty })
        #expect(uploader.started.isEmpty)
        #expect(model.recent.isEmpty == restored)
        guard case .restored = batch.rows.first?.state else { return #expect(!restored && batch.rows.first?.result != nil) }
        #expect(restored)
    }

    /// Working on a file again, from its card or a batch: what goes up comes from the file as it was
    /// at the click, or as Undo put it back.
    @Test(arguments: ["card", "batch", "restored card"]) func anotherRunSendsWhatWasChosen(way: String) async throws {
        let (harness, uploader) = try heldUploads(gate: WorkGate(limit: 1), uploadGate: WorkGate(limit: 1))
        uploader.answer()
        let model = harness.model, file = harness.temp.file("two.png"), theirs = Data(repeating: 0x43, count: 150_000)
        let batch = way == "batch" ? model.openBatch(origin: .dropZone) : nil
        if let batch { await model.run(harness.job(harness.temp.file("one.png"), origin: .dropZone), batch: batch) }
        await model.run(harness.job(file, origin: .dropZone), batch: batch)
        try EsclopSettings.uploadAutomatically.set(["dropZone"], in: harness.settings.store)
        if let batch {
            await model.restore(batch.rows[1])
            model.restoreBackup = { service, result in
                try theirs.write(to: file, options: .atomic)
                return try await service.restoreBackup(of: result, deleteBackup: false)
            }
            await model.rerun(batch.rows, compression: .aggressive)
            #expect(await eventually { !batch.isRunning && model.activeFiles == 0 && model.uploadsUnderWay.isEmpty })
            #expect(uploader.started == ["one.png"])
        } else {
            let card = try #require(model.cards.last)
            if way == "card" {
                await model.restore(try #require(card.result))
                model.reprocess(card, choice: OptimiseChoice(compression: .aggressive))
                try theirs.write(to: file, options: .atomic)
            } else {
                model.restoreBackup = { service, result in
                    let outcome = try await service.restoreBackup(of: result, deleteBackup: false)
                    try theirs.write(to: file, options: .atomic)
                    return outcome
                }
                model.reprocess(card, choice: OptimiseChoice(compression: .aggressive))
            }
            #expect(await eventually { !card.restoring && !card.isWorking && model.activeFiles == 0 && model.uploadsUnderWay.isEmpty })
            #expect(uploader.started.isEmpty)
        }
        #expect(try Data(contentsOf: file) == theirs)
    }

    /// The ordinary case of the same: nothing changed, and the new result goes up.
    @Test(arguments: [OutputLocation.inPlace, .sameFolder]) func anotherRunUploadsItsResult(location: OutputLocation) async throws {
        let (harness, uploader) = try heldUploads(gate: WorkGate(limit: 1), uploadGate: WorkGate(limit: 1))
        uploader.answer()
        let model = harness.model
        try EsclopSettings.uploadAutomatically.set(["dropZone"], in: harness.settings.store)
        await model.run(harness.job(harness.temp.file("again.png"), origin: .dropZone, location: location))
        let card = try #require(model.cards.last)
        #expect(await eventually { model.uploadsUnderWay.isEmpty && uploader.started.count == 1 })
        model.reprocess(card, choice: OptimiseChoice(compression: .aggressive))
        #expect(await eventually { !card.restoring && !card.isWorking && model.activeFiles == 0 && model.uploadsUnderWay.isEmpty && uploader.started.count == 2 })
    }

    /// Retry sends the file as it is at the click.
    @Test func retrySendsWhatWasAskedFor() async throws {
        let (harness, uploader) = try heldUploads(gate: WorkGate(limit: 1), uploadGate: WorkGate(limit: 1))
        uploader.answer(failing: true)
        let file = harness.temp.png("retry.png"), theirs = try Data(contentsOf: file) + Data("with its place".utf8)
        try harness.model.service.context.pipelines.save(PipelineParser.parse("upload(to: \"Fake\")", name: "Send"))
        var job = harness.job(file)
        job.operation = .pipeline("Send")
        await harness.model.run(job)
        #expect(uploader.started.count == 1)
        let card = try #require(harness.model.cards.first)
        uploader.answer()
        harness.model.perform(.retry, on: card)
        try theirs.write(to: file, options: .atomic)
        #expect(await eventually { harness.model.cards.last?.id != card.id && harness.model.cards.last?.isWorking == false })
        #expect(uploader.started.count == 1)
    }

    /// A card's file that is gone at the click is not whatever appears there later.
    @Test func aMissingFileIsNotReplacedByALaterOne() async throws {
        let gate = WorkGate(limit: 1)
        let (harness, uploader) = try heldUploads(gate: gate, uploadGate: WorkGate(limit: 1))
        uploader.answer()
        let file = harness.temp.png("initial.png"), original = try Data(contentsOf: file)
        await harness.model.run(harness.job(file))
        let card = try #require(harness.model.cards.first)
        try harness.model.service.context.pipelines.save(PipelineParser.parse("upload(to: \"Fake\")", name: "Send"))
        try FileManager.default.removeItem(at: file)
        await gate.acquire()
        harness.model.runPipeline("Send", on: card)
        try #require(await queued(1, at: gate))
        try original.write(to: file)
        await gate.release()
        #expect(await eventually { harness.model.activeFiles == 0 })
        #expect(uploader.started.isEmpty)
    }

    /// Restoring several at once stops their uploads too.
    @Test func restoringSeveralStopsTheirUploads() async throws {
        let (harness, uploader) = try heldUploads(gate: WorkGate(limit: 1), uploadGate: WorkGate(limit: 1))
        await harness.model.run(harness.job(harness.temp.file("undo.png")))
        await harness.model.run(harness.job(harness.temp.file("other.png")))
        let card = try #require(harness.model.cards.first)
        harness.model.upload(card)
        try #require(await eventually { uploader.active == 1 })
        let task = card.uploadTask
        #expect(await harness.model.restore(harness.model.cards.compactMap(\.result)) == 2)
        uploader.answer()
        await task?.value
        #expect(card.link == nil && card.upload == nil)
        // Every card shows its original, so none offers to upload it as the result.
        let cards = harness.model.cards.filter { if case .notice = $0.phase { false } else { true } }
        #expect(cards.count == 2)
        for card in cards {
            guard case .restored = card.phase else { Issue.record("still shows its result"); continue }
            #expect(card.sourceVersion == FileVersion(card.source))
        }
    }

    /// Restored from Originals, whose results have ids of their own, while the job that made it ends.
    @Test(arguments: [1, 2]) func aJobEndingDuringARestoreStaysUndone(restored: Int) async throws {
        let (harness, uploader) = try heldUploads(gate: WorkGate(limit: 1), uploadGate: WorkGate(limit: 1))
        uploader.answer()
        let model = harness.model, slow = WorkGate(limit: 1), end = DispatchSemaphore(value: 0)
        try EsclopSettings.uploadAutomatically.set(["dropZone"], in: harness.settings.store)
        if restored == 2 { await model.run(harness.job(harness.temp.file("before.png"), origin: .app)) }
        let file = harness.temp.file("during.png")
        await slow.acquire()
        model.restoreBackup = { service, result in
            await slow.acquire()
            await slow.release()
            return try await service.restoreBackup(of: result, deleteBackup: false)
        }
        defer { end.signal() }
        // As long as a busy Mac takes to ask for the undo: a job that ends before it may upload.
        harness.afterwards.edit { _ in if end.wait(timeout: .now() + 120) == .timedOut { Issue.record("the job ended before the undo") } }
        let run = Task { await model.run(harness.job(file, origin: .dropZone)) }
        try #require(await eventually { AppModel.size(of: file) == 40_000 })
        let originals = OriginalsModel(app: model)
        await originals.load()
        try #require(originals.items.count == restored)
        let undo = Task { await originals.restore(originals.items) }
        try #require(await queued(1, at: slow))
        end.signal()
        _ = await run.value
        try #require(!model.recent.isEmpty)
        // Enough others to push it out of Recent before its original is back.
        if restored == 1 {
            for n in 0 ..< AppModel.recentLimit {
                let other = harness.temp.file("other-\(n).png")
                model.record(OptimisationResult(source: other, output: other, kind: .image, bytesBefore: 2, bytesAfter: 1, startedAt: Date(), finishedAt: Date()))
            }
        }
        await slow.release()
        await undo.value
        #expect(!(model.recent + model.service.results.recent(limit: 100)).contains { $0.source == file })
        #expect(model.cards.filter { $0.source == file }.count == 1)
        #expect(model.cards.allSatisfy { $0.result == nil })
        #expect(await eventually { model.uploadsUnderWay.isEmpty })
        #expect(uploader.started.isEmpty, "\(uploader.started)")
    }

    /// `openWith` an upload app is a step that sends files: held to its version, and from the
    /// command line it gets a copy too.
    @Test func openWithAnUploadAppSendsFiles() async throws {
        let harness = Harness(), file = harness.temp.png("shared.png"), bytes = try Data(contentsOf: file)
        #expect(try PipelineParser.parse("openWith(app: \"Dropshare\")", name: "a").sendsFiles)
        #expect(try PipelineParser.parse("openWith(app: \"Dropshare 5.app\")", name: "a").sendsFiles)
        #expect(try !PipelineParser.parse("openWith(app: \"Preview\")", name: "a").sendsFiles)
        let commands = OpenedFiles()
        let host = CommandLinePipelineHost(commands: commands)
        for app in ["Dropshare", "Preview"] {
            _ = await PipelineRunner(engine: harness.model.service.context.engine, host: host).run(steps: [.openWith(app: app)], on: [file])
        }
        let opened = commands.paths.withLock { $0 }
        try #require(opened.count == 2)
        #expect(opened[0] != file.path && opened[1] == file.path)
        #expect(try Data(contentsOf: URL(fileURLWithPath: opened[0])) == bytes)
        try FileManager.default.removeItem(at: URL(fileURLWithPath: opened[0]).deletingLastPathComponent())
    }

    private final class OpenedFiles: CommandRunner {
        let paths = OSAllocatedUnfairLock<[String]>(initialState: [])
        func run(_: URL, _ arguments: [String], environment _: [String: String]?, input _: Data?) async throws -> CommandOutput {
            paths.withLock { $0.append(arguments.last ?? "") }
            return CommandOutput(status: 0, stdout: "", stderr: "")
        }
    }

    /// The Share tab's upload app gets a copy too; any other app the file itself.
    @Test func anUploadAppGetsACopyFromTheCard() async throws {
        let harness = Harness()
        let file = harness.temp.png("shared.png"), bytes = try Data(contentsOf: file)
        let card = ResultCard(jobID: UUID(), source: file, origin: .app, bytesBefore: 1000, phase: .unchanged(bytes: 1000))
        var opened: [URL] = []
        harness.model.openWithApp = { file, _ in opened.append(file) }
        harness.model.open(card, with: URL(fileURLWithPath: "/System/Applications/Preview.app"))
        #expect(opened == [card.shownFile])
        harness.model.open(card, with: URL(fileURLWithPath: "/Applications/Dropshare.app"))
        #expect(await eventually { opened.count == 2 })
        try Data("other".utf8).write(to: file, options: .atomic)
        let given = try #require(opened.last)
        #expect(try Data(contentsOf: given) == bytes && given.lastPathComponent == "shared.png")
        try FileManager.default.removeItem(at: given.deletingLastPathComponent())
    }

    /// Undo while the result uploads: the original's card shows no link of the result.
    @Test func undoStopsTheUpload() async throws {
        let (harness, uploader) = try heldUploads(gate: WorkGate(limit: 1), uploadGate: WorkGate(limit: 1))
        await harness.model.run(harness.job(harness.temp.file("undo.png")))
        let card = try #require(harness.model.cards.first), result = try #require(card.result)
        harness.model.upload(card)
        try #require(await eventually { uploader.active == 1 })
        #expect(await harness.model.restore(result))
        uploader.answer()
        #expect(await eventually { uploader.active == 0 })
        try await Task.sleep(for: .milliseconds(100))
        #expect(card.upload == nil && card.link == nil)
    }

    /// A result changed from its card while it uploads: the link is of the new one, never the old.
    @Test func aCardShowsNoLinkOfItsEarlierFile() async throws {
        let (harness, uploader) = try heldUploads(gate: WorkGate(limit: 1), uploadGate: WorkGate(limit: 1))
        try EsclopSettings.uploadAutomatically.set(["dropZone"], in: harness.settings.store)
        let file = harness.temp.file("full.png")
        await harness.model.run(harness.job(file, origin: .dropZone))
        let card = try #require(harness.model.cards.first)
        try #require(await eventually { uploader.active == 1 })
        let earlier = uploader.sent["full.png"]
        harness.afterwards.edit { try? Data("another size".utf8).write(to: $0) }
        harness.model.downscale(card, to: 0.5)
        #expect(await eventually { harness.requests.requests.count == 2 && !card.isWorking })
        #expect(card.link == nil)
        uploader.answer()
        // The second was changed before its upload, so nothing of it goes, nor the first one's link.
        #expect(await eventually { if case .failed = card.upload { true } else { false } })
        #expect(uploader.started.count == 1)

        harness.model.upload(card)
        #expect(await eventually { card.link != nil })
        #expect(try uploader.sent["full.png"] == Data(contentsOf: file) && uploader.sent["full.png"] != earlier)
        // Nor does the link stay while the file is made again.
        uploader.hold()
        harness.model.downscale(card, to: 0.25)
        #expect(await eventually { harness.requests.requests.count == 3 && !card.isWorking })
        #expect(card.link == nil)
        uploader.answer()
        #expect(await eventually { card.link != nil })
    }

    /// An upload asked for by the command line or an agent sends the file as it was then, whatever
    /// takes its place while it waits; one that cannot be copied is not sent.
    @Test func aWaitingExplicitUploadSendsTheFileAsItWas() async throws {
        let uploads = WorkGate(limit: 1)
        let (harness, uploader) = try heldUploads(gate: WorkGate(limit: 1), uploadGate: uploads)
        let first = Task { await harness.model.run(uploadJob(harness, ["ahead.png"])) }
        #expect(await eventually { uploader.active == 1 })
        let job = uploadJob(harness, ["asked.png", "gone.png", "stopped.png"])
        try FileManager.default.removeItem(at: job.request.sources[1])
        let asked = job.request.sources[0], before = try Data(contentsOf: asked)
        var only = job
        only.request.sources = [asked, job.request.sources[1]]
        var other = job
        other.request.sources = [job.request.sources[2]]
        let waiting = Task { [only] in await harness.model.run(only) }
        let stopped = Task { [other] in await harness.model.run(other) }
        #expect(await eventually { !copies(named: "asked.png").isEmpty && !copies(named: "stopped.png").isEmpty })
        #expect(await queued(3, at: uploads))
        try Data("the original, with its place".utf8).write(to: asked)
        stopped.cancel()
        uploader.answer()
        _ = await (first.value, stopped.value)
        let report = await waiting.value
        #expect(uploader.sent["asked.png"] == before)
        #expect(report.results.first?.link?.lastPathComponent == "asked.png" && report.results.first?.source == asked)
        #expect(report.failures.map(\.source.lastPathComponent) == ["gone.png"])
        #expect(!uploader.started.contains("gone.png") && !uploader.started.contains("stopped.png"))
        for name in ["ahead.png", "asked.png", "stopped.png"] { #expect(copies(named: name).isEmpty, "\(name)") }
    }

    /// A workflow that left the file as it was made nothing to send: the original stays here.
    @Test func aWorkflowThatDidNothingUploadsNothing() async throws {
        let (harness, uploader) = try heldUploads(gate: WorkGate(limit: 1), uploadGate: WorkGate(limit: 1))
        uploader.answer()
        try EsclopSettings.uploadAutomatically.set(["dropZone"], in: harness.settings.store)
        for (name, steps) in [("Rejects", "if(regex: \"^never$\") -> optimise"), ("Only a filter", "if(regex: \"png\")"), ("Copies first", "copy(to: \"before-filter.png\") -> if(regex: \"^never$\") -> stripExif")] {
            try harness.model.service.context.pipelines.save(PipelineParser.parse(steps, name: name))
            var job = harness.job(harness.temp.png("\(name).png"), origin: .dropZone)
            job.operation = .pipeline(name)
            #expect(await harness.model.run(job).results.count == 1, "\(name)")
        }
        // Another spelling of its own name: the copy step has nothing to copy.
        let original = harness.temp.png("OriginalName.png")
        if FileManager.default.fileExists(atPath: harness.temp.url.appendingPathComponent("originalname.png").path) {
            try harness.model.service.context.pipelines.save(PipelineParser.parse("copy(to: \"originalname.png\")", name: "Other letters"))
            var job = harness.job(original, origin: .dropZone)
            job.operation = .pipeline("Other letters")
            #expect(await harness.model.run(job).results.count == 1)
        }
        var job = harness.job(harness.temp.png("made.png"), origin: .dropZone)
        try harness.model.service.context.pipelines.save(PipelineParser.parse("optimise", name: "Works"))
        job.operation = .pipeline("Works")
        await harness.model.run(job)
        #expect(await eventually { uploader.started.contains("made.png") })
        #expect(uploader.started == ["made.png"])
    }

    func copies(named name: String) -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: UploadCopy.folder, includingPropertiesForKeys: nil)) ?? [])
            .map { $0.appendingPathComponent(name) }.filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// Pausing a batch of uploads holds the ones that wait for a turn.
    @Test func aPausedBatchHoldsItsUploads() async throws {
        let uploads = WorkGate(limit: 1)
        let (harness, uploader) = try heldUploads(gate: WorkGate(limit: 1), uploadGate: uploads)
        try EsclopSettings.batchWindowFrom.set(2, in: harness.settings.store)
        let job = Task { await harness.model.run(uploadJob(harness, ["1.png", "2.png", "3.png"], showUI: true)) }
        #expect(await eventually { uploader.active == 1 })
        #expect(await queued(2, at: uploads))
        let batch = try #require(harness.model.batch)
        batch.pause()
        uploader.answer()
        #expect(await eventually { batch.finished == 1 })
        #expect(await queued(0, at: uploads))
        try await Task.sleep(for: .milliseconds(200))
        #expect(uploader.started.count == 1, "the others wait")
        batch.resume()
        #expect(await job.value.results.count == 3)
        #expect(await uploads.inUse == 0)
    }

    func heldUploads(gate: WorkGate, uploadGate: WorkGate) throws -> (Harness, HeldUploader) {
        let harness = Harness(gate: gate, uploadGate: uploadGate)
        let uploader = HeldUploader()
        try EsclopSettings.uploadTargets.set(UploadTarget.encode([UploadTarget(name: "Fake", endpoint: "https://s3.example.invalid", bucket: "b")]), in: harness.settings.store)
        harness.model.uploader = uploader
        return (harness, uploader)
    }

    func uploadJob(_ harness: Harness, _ names: [String], showUI: Bool = false) -> OptimisationJob {
        OptimisationJob(request: OptimisationRequest(sources: names.map(harness.temp.png), origin: .cli, showResultUI: showUI), operation: .upload(target: nil))
    }

    func queued(_ count: Int, at gate: WorkGate) async -> Bool {
        for _ in 0 ..< 6000 {
            if await gate.queued == count { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return false
    }

    /// A server that answers only when told to, and counts the uploads it holds.
    /// Sendable by hand: the state is behind `lock`.
    final class HeldUploader: FileUploading, @unchecked Sendable {
        private let lock = NSLock()
        private var state = (held: true, fails: false, active: 0, peak: 0, started: [String](), sent: [String: Data]())

        var active: Int { lock.withLock { state.active } }
        var peak: Int { lock.withLock { state.peak } }
        var started: [String] { lock.withLock { state.started } }
        /// The bytes of each file when its turn came.
        var sent: [String: Data] { lock.withLock { state.sent } }
        func hold() { lock.withLock { state.held = true } }
        func answer(failing: Bool = false) { lock.withLock { (state.held, state.fails) = (false, failing) } }

        func upload(_ file: URL, to target: String?, progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
            lock.withLock {
                state.active += 1
                state.peak = max(state.peak, state.active)
                state.started.append(file.lastPathComponent)
                state.sent[file.lastPathComponent] = try? Data(contentsOf: file)
            }
            defer { lock.withLock { state.active -= 1 } }
            while lock.withLock({ state.held }) { try await Task.sleep(for: .milliseconds(5)) }
            if lock.withLock({ state.fails }) { throw EsclopError.other("The network connection was lost.") }
            return URL(string: "https://files.example.com/\(file.lastPathComponent)")!
        }
    }

    /// Uploads at once, except `last.png`, which fails after the others are done.
    struct SlowLastUploader: FileUploading {
        func upload(_ file: URL, to target: String?, progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
            guard file.lastPathComponent != "last.png" else {
                try await Task.sleep(for: .milliseconds(300))
                throw EsclopError.other("The upload target did not answer.")
            }
            return URL(string: "https://files.example.com/\(file.lastPathComponent)")!
        }
    }

    @Test func aPublicLinkNeedsItsPathAndR2NeedsAPublicLink() {
        var target = UploadTarget(name: "R2", endpoint: "https://account.r2.cloudflarestorage.com", bucket: "pictures", region: "auto")
        #expect(target.problem == nil)
        #expect(target.linkWarning != nil, "R2's endpoint never serves the copied link")
        target.publicURL = "https://files.example.com/latest.png"
        #expect(target.problem != nil, "every upload would copy the same address")
        target.publicURL = "https://files.example.com/{path}"
        #expect(target.problem == nil && target.linkWarning == nil)
        #expect(UploadTarget(name: "S3", endpoint: "https://s3.eu-west-1.amazonaws.com", bucket: "b").linkWarning == nil)
    }

    @Test func aFileOverFiveGigabytesIsRefusedBeforeItGoes() async throws {
        let temp = TempDir()
        let file = temp.file("huge.mov", bytes: 0)
        // Sparse: no disk is used.
        let handle = try FileHandle(forWritingTo: file)
        try handle.truncate(atOffset: UInt64(S3Uploader.largestPut) + 1)
        try handle.close()
        let target = UploadTarget(name: "Nowhere", endpoint: "https://s3.example.invalid", bucket: "b")
        let keys = UploadCredentials(accessKeyID: "AKIDEXAMPLE", secret: "x")
        await #expect(throws: EsclopError.invalidArgument(Strings.format("%@ is larger than 5 GB, the most L’Esclop can upload in one go.", "huge.mov"))) {
            try await S3Uploader().upload(file, to: target, key: "huge.mov", credentials: keys)
        }
    }

    @Test func damagedKeysAreNamedNotTakenForMissing() throws {
        let store = KeychainCredentialStore(service: "dev.esclop.app-tests.\(UUID().uuidString)")
        guard ProcessInfo.processInfo.environment["CI"] == nil else { return }
        defer { try? store.remove(for: "t") }
        let item: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: store.service, kSecAttrAccount as String: "t", kSecValueData as String: Data("not json".utf8)]
        #expect(SecItemAdd(item as CFDictionary, nil) == errSecSuccess)
        #expect(throws: EsclopError.self) { _ = try store.credentials(for: "t") }
    }

    @Test func keysGoToTheKeychainStoreNeverToTheSettings() throws {
        let settings = TestSettings()
        let model = SettingsViewModel(provider: RegistrySettingsProvider(store: settings.store), extraRows: [])
        let keychain = MemoryCredentialStore()
        model.uploads = UploadSettingsSupport(credentials: keychain) { _, _ in URL(string: "https://example.invalid")! }
        var draft = UploadTargetDraft(nil, keysSaved: false)
        draft.target = UploadTarget(name: "R2", endpoint: "https://account.r2.cloudflarestorage.com", bucket: "pics", region: "auto")
        #expect(draft.problem(others: []) != nil, "no keys yet")
        draft.accessKeyID = "AKIDEXAMPLE"
        draft.secret = "very-secret-value"
        #expect(draft.problem(others: []) == nil)
        try draft.save(model: model)
        #expect(try keychain.credentials(for: "R2")?.secret == "very-secret-value")
        // Nothing the command line, an agent or the settings file can read holds the secret.
        let stored = try RegistrySettingsProvider(store: settings.store).descriptor(forKey: "uploadTargets")
        let json = String(data: try JSONEncoder().encode(stored), encoding: .utf8) ?? ""
        #expect(json.contains("pics") && !json.contains("very-secret-value") && !json.contains("AKIDEXAMPLE"))
        let file = settings.store.defaults.dictionaryRepresentation().description
        #expect(!file.contains("very-secret-value"))
        // A rename moves the keys; removing the target removes them.
        var rename = UploadTargetDraft(model.uploadTargets[0], keysSaved: true)
        rename.target.name = "Cloudflare"
        try rename.save(model: model)
        #expect(try keychain.credentials(for: "R2") == nil)
        #expect(try keychain.credentials(for: "Cloudflare")?.accessKeyID == "AKIDEXAMPLE")
        UploadTargetList.remove(model.uploadTargets[0], model: model)
        #expect(model.uploadTargets.isEmpty)
        #expect(try keychain.credentials(for: "Cloudflare") == nil)
    }

    /// The Uploads pane in a window while its targets change under it: added, renamed (the
    /// default following), removed, and changed by another process.
    @Test func thePaneFollowsItsTargets() async throws {
        let settings = TestSettings()
        let model = SettingsViewModel(provider: RegistrySettingsProvider(store: settings.store), defaults: settings.store.defaults, extraRows: [])
        model.uploads = UploadSettingsSupport(credentials: MemoryCredentialStore()) { _, _ in URL(string: "https://example.invalid")! }
        model.pane = .uploads
        let window = NSWindow(contentViewController: NSHostingController(rootView: SettingsView(model: model)))
        window.isReleasedWhenClosed = false
        window.setContentSize(CGSize(width: 800, height: 620))
        window.orderFrontRegardless()
        defer { window.close() }
        func settle() async throws {
            try await Task.sleep(for: .milliseconds(120))
            window.contentView?.layoutSubtreeIfNeeded()
        }
        try await settle()
        var draft = UploadTargetDraft(nil, keysSaved: false)
        draft.target = UploadTarget(name: "A", endpoint: "https://s3.amazonaws.com", bucket: "a")
        draft.accessKeyID = "id"
        draft.secret = "secret"
        try draft.save(model: model)
        model.set("uploadTarget", to: .string("A"))
        try await settle()
        var rename = UploadTargetDraft(model.uploadTargets[0], keysSaved: true)
        rename.target.name = "B"
        try rename.save(model: model)
        try await settle()
        #expect(model.value("uploadTarget")?.stringValue == "B", "the default follows the rename")
        // Another process empties the list while the pane shows it.
        try EsclopSettings.uploadTargets.set([], in: settings.store)
        try await settle()
        #expect(await eventually(.seconds(5)) { model.uploadTargets.isEmpty })
        try await settle()
    }

    @Test func keysTravelOnlyOverHttpsExceptToThisMac() {
        #expect(UploadTarget(name: "a", endpoint: "http://files.example.com", bucket: "b").problem != nil)
        #expect(UploadTarget(name: "a", endpoint: "http://127.0.0.1:9000", bucket: "b").problem == nil)
        #expect(UploadTarget(name: "a", endpoint: "https://s3.amazonaws.com", bucket: "b").problem == nil)
        let virtual = UploadTarget(name: "a", endpoint: "https://s3.eu-west-1.amazonaws.com", bucket: "pics", pathStyle: false)
        #expect(virtual.objectURL(key: "x/y.png")?.absoluteString == "https://pics.s3.eu-west-1.amazonaws.com/x/y.png")
    }

    /// The real login Keychain. Not on CI: a runner's keychain can be locked, and writing to it
    /// then waits for a password prompt nobody answers.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["CI"] == nil, "the runner's keychain may be locked"))
    func theKeychainStoreRoundTrips() throws {
        let store = KeychainCredentialStore(service: "dev.esclop.app-tests.\(UUID().uuidString)")
        defer { try? store.remove(for: "t") }
        #expect(try store.credentials(for: "t") == nil)
        try store.save(UploadCredentials(accessKeyID: "a", secret: "s"), for: "t")
        try store.save(UploadCredentials(accessKeyID: "a2", secret: "s2"), for: "t")
        #expect(try store.credentials(for: "t") == UploadCredentials(accessKeyID: "a2", secret: "s2"))
        try store.remove(for: "t")
        #expect(try store.credentials(for: "t") == nil)
    }

    @Test func theUploadStepReadsAndWritesAndExplains() throws {
        let pipeline = try PipelineParser.parse("optimise -> upload(to: \"R2\")", name: "x")
        #expect(pipeline[nil].last == .upload(target: "R2"))
        #expect(PipelineSerializer.serialize(pipeline).contains("upload(to: \"R2\")"))
        #expect(pipeline.usesUploads)
        #expect(try PipelineParser.parse("upload", name: "y")[nil] == [.upload(target: nil)])
        #expect(PipelineLanguage.describe(pipeline).contains("upload it to “R2”"))
    }
}

final class Fractions: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [Double] = []
    func add(_ value: Double) { lock.withLock { stored.append(value) } }
    var values: [Double] { lock.withLock { stored } }
}
