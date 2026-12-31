// SPDX-License-Identifier: GPL-3.0-or-later
//
// Runs an `OptimisationJob` in this process: one engine call per file, events as it goes. The CLI
// and the MCP server use it when the app is not running; the app can use it as the body of its
// `AppRequestHandler.perform`.

import EsclopCore
import Foundation

/// Runs a pipeline (a saved name, a built-in preset or inline steps) on one file. EsclopMCP adapts
/// `PipelineRunner`; the app can pass the same adapter to `JobExecutor`.
public protocol PipelineRunning: Sendable {
    /// Whether the pipeline has steps that run the person's code (`runScript`, `runShortcut`).
    func usesScripts(_ pipeline: String) throws -> Bool

    /// Whether the pipeline has `upload` steps.
    func usesUploads(_ pipeline: String) throws -> Bool

    func run(
        pipeline: String, on source: URL, request: OptimisationRequest, engine: any OptimisationEngine,
        progress: @escaping @Sendable (OptimisationProgress) -> Void
    ) async throws -> OptimisationResult
}

/// A pipeline step failed (or the run was cancelled) after earlier steps had already changed the
/// file. `partial` is what they made, with its backup, so it is reported and can be restored.
public struct PipelineStepFailure: Error, Sendable {
    /// The step as pipeline text; nil when the run stopped between steps (a cancel).
    public var step: String?
    public var error: EsclopError
    public var partial: OptimisationResult?

    public init(step: String?, error: EsclopError, partial: OptimisationResult?) {
        self.step = step
        self.error = error
        self.partial = partial
    }
}

extension PipelineRunning {
    /// Whether the pipeline has `upload` steps, which agents need `allowUploads` for.
    public func usesUploads(_ pipeline: String) throws -> Bool { false }
}

/// Uploads a file to an upload target and returns its link. Only the app has one: the
/// credentials are in its Keychain, so the command line and the MCP server send uploads there.
public protocol FileUploading: Sendable {
    func upload(_ file: URL, to target: String?, progress: @escaping @Sendable (Double) -> Void) async throws -> URL
    /// Sends `copy`, made of `file` earlier, under the name and place `file` gives it.
    func upload(_ copy: URL, of file: URL, to target: String?, progress: @escaping @Sendable (Double) -> Void) async throws -> URL
}

public extension FileUploading {
    func upload(_ copy: URL, of _: URL, to target: String?, progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        try await upload(copy, to: target, progress: progress)
    }
}

public struct JobExecutor: Sendable {
    public var engine: any OptimisationEngine
    public var pipelineRunner: (any PipelineRunning)?
    /// Uploads (`JobOperation.upload`); nil outside the app.
    public var uploader: (any FileUploading)?
    public var pdf: PDFPageTools
    public var backups: URL
    /// False for an agent without that permission: a file that is there is not replaced.
    package var mayOverwrite = true

    public init(engine: any OptimisationEngine, pipelineRunner: (any PipelineRunning)? = nil, uploader: (any FileUploading)? = nil, backups: URL = Paths.backups) {
        self.engine = engine
        self.pipelineRunner = pipelineRunner
        self.uploader = uploader
        self.pdf = PDFPageTools()
        self.backups = backups
    }

    public func run(_ job: OptimisationJob, events: @escaping @Sendable (JobEvent) -> Void = { _ in }) async -> JobReport {
        var report = JobReport(route: "in-process")
        for source in job.request.sources {
            if Task.isCancelled {
                let failure = FileFailure(source: source, error: .cancelled)
                report.failures.append(failure)
                events(.failure(failure))
                continue
            }
            do {
                var one = job
                one.request = job.request.asked(for: source)
                let result = try await process(source, job: one) { events(.progress($0)) }
                report.results.append(result)
                events(.result(result))
            } catch let failed as PipelineStepFailure {
                if let partial = failed.partial {
                    report.results.append(partial)
                    events(.result(partial))
                }
                let failure = FileFailure(source: source, error: failed.error, step: failed.step)
                report.failures.append(failure)
                events(.failure(failure))
            } catch {
                let failure = FileFailure(source: source, error: .wrap(error))
                report.failures.append(failure)
                events(.failure(failure))
            }
        }
        return report
    }

    /// `copy`: what an upload sends, made of `source` when it was asked for; without one it sends
    /// `source` as it is now.
    public func process(
        _ source: URL, job: OptimisationJob, sending copy: URL? = nil,
        progress: @escaping @Sendable (OptimisationProgress) -> Void
    ) async throws -> OptimisationResult {
        // A folder that took the file's name since is not the file: a workflow would move all of it.
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: (copy ?? source).path, isDirectory: &isDirectory), !isDirectory.boolValue else { throw EsclopError.fileNotFound(source.path) }
        // ponytail: every origin, so a link in a watched folder to a file without an extension
        // there shows this failure too; skip links in `WatchPlan.decide` if that card is seen.
        if PathInput.isLink(source) { throw EsclopError.leftAsIs(PathInput.unnamedLink) }
        let request = job.request
        // Not what was asked for: refused before any work.
        if copy == nil { try request.sourceVersion?.checkStillThere(source) }
        // Read before the work: a save during it makes this another version than the one there after.
        let read = request.sourceVersion ?? FileVersion(source)
        var result = try await perform(source, job: job, sending: copy, progress: progress)
        if result.backup == nil { result.madeFrom = isSameName(result.output, source) ? result.placed ?? read : read }
        return result
    }

    private func perform(
        _ source: URL, job: OptimisationJob, sending copy: URL?,
        progress: @escaping @Sendable (OptimisationProgress) -> Void
    ) async throws -> OptimisationResult {
        let request = job.request
        switch job.operation {
        case .optimise:
            return try await engine.optimise(source, request: request, progress: progress)
        case let .convert(format):
            return try await engine.convert(source, to: format, request: request, progress: progress)
        case let .downscale(factor):
            guard factor > 0, factor <= 1 else { throw EsclopError.invalidArgument("The downscale factor is between 0 and 1, 0.5 is half the width and height") }
            return try await engine.downscale(source, factor: factor, request: request, progress: progress)
        case let .crop(size):
            return try await engine.crop(source, to: size, request: request, progress: progress)
        case let .fit(bytes):
            guard bytes > 0 else { throw EsclopError.invalidArgument("The target size must be positive") }
            return try await engine.fit(source, underBytes: bytes, request: request, progress: progress)
        case .stripMetadata:
            return try await engine.stripMetadata(source, request: request)
        case let .pipeline(pipeline):
            guard let pipelineRunner else {
                throw EsclopError.toolMissing("pipeline runner")
            }
            return try await pipelineRunner.run(pipeline: pipeline, on: source, request: request, engine: engine, progress: progress)
        case let .cropPDF(spec):
            return try await pdfOperation(source, request: request, suffix: "cropped", step: "crop-pdf \(spec.aspectRatio)") { output, read in
                try pdf.crop(source, spec: spec, to: output, read: read)
            }
        case .uncropPDF:
            return try await pdfOperation(source, request: request, suffix: "uncropped", step: "uncrop-pdf") { output, read in
                try pdf.uncrop(source, to: output, read: read)
            }
        case let .upload(target):
            guard let uploader else { throw EsclopError.appNotRunning }
            let started = Date()
            let size = Self.size(of: copy ?? source)
            let link = try await uploader.upload(copy ?? source, of: source, to: target) { fraction in
                progress(OptimisationProgress(requestID: request.id, source: source, fraction: fraction, message: "upload"))
            }
            return OptimisationResult(
                source: source, output: source, kind: MediaKind.of(source) ?? .image,
                bytesBefore: size, bytesAfter: size, startedAt: started, finishedAt: Date(),
                steps: ["uploaded: \(link.absoluteString)"], link: link, requestID: request.id
            )
        }
    }

    /// `body` gets the version of the source that was backed up, and may replace only that one.
    func pdfOperation(
        _ source: URL, request: OptimisationRequest, suffix: String, step: String,
        _ body: (Occupant, FileVersion?) throws -> PDFPageTools.Written
    ) async throws -> OptimisationResult {
        guard MediaKind.of(source) == .pdf else { throw EsclopError.unsupportedFile("\(source.path) is not a PDF") }
        let started = Date()
        let read = request.sourceVersion ?? FileVersion(source)
        let before = Self.size(of: source)
        let output = try OutputPlanner.destination(for: source, location: request.location, suffix: suffix)
        // By name: another hard link of the source is another file to keep, though it holds the
        // same version.
        let isSource = isSameName(output, source)
        let isSameFile = FileIdentity(output).map { $0 == FileIdentity(source) } == true
        let there = Occupant(output, known: isSameFile ? read : nil)
        if !mayOverwrite, there.version != nil { throw EsclopError.notPermitted(EsclopError.agentOverwriteMessage) }
        // Another file that a template names is kept too, as the engines keep it.
        var kept: URL?
        if there.version != nil { kept = try OutputPlanner.backup(isSource ? source : output, into: backups) }
        let backup = isSource ? kept : nil
        let written: PDFPageTools.Written
        do {
            written = try body(there, read)
        } catch {
            // Nothing was replaced: no backup of it in Originals.
            if let kept, let entry = BackupStore(root: backups).entry(forBackup: kept) { try? BackupStore(root: backups).delete(entry) }
            throw error
        }
        // The manifest again, now the result is in place: Originals takes its time as the finish.
        if let backup, let entry = BackupStore(root: backups).entry(forBackup: backup) { _ = try? BackupStore(root: backups).setOutput(output, for: entry, placed: written.placed) }
        var result = OptimisationResult(
            source: source, output: output, backup: backup, kind: .pdf,
            bytesBefore: before, bytesAfter: Self.size(of: output),
            startedAt: started, finishedAt: Date(), steps: ["\(step) (\(written.pages) pages)"], requestID: request.id
        )
        result.placed = written.placed
        return result
    }

    static func size(of url: URL) -> Int {
        ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.intValue ?? 0
    }
}

/// Where an operation writes, following `OutputLocation`: the same rule as the engines
/// (`OutputLocation.destination`), so in place never replaces a sibling and a relative template
/// starts in the source's folder everywhere.
public enum OutputPlanner {
    /// `.sameFolder` names the file `<name>-<suffix>`. Creates the folder it lands in.
    public static func destination(for source: URL, location: OutputLocation, suffix: String, extension ext: String? = nil) throws -> URL {
        let target = location.destination(for: source, extension: ext ?? source.pathExtension, sameFolderTemplate: "%f-\(suffix)")
        try Paths.ensure(target.deletingLastPathComponent())
        return target
    }

    /// The file a job would write for `source` when `location` is a path, for the permission gate.
    public static func plannedFile(for source: URL, location: OutputLocation, operation: JobOperation) -> URL? {
        guard case .path = location else { return nil }
        var ext = source.pathExtension
        if case let .convert(format) = operation { ext = format == .gifVideo ? "gif" : format.rawValue }
        return location.destination(for: source, extension: ext)
    }

    /// Copies `source` into the backups folder with its manifest, so retention prunes it like
    /// any other backup, and returns the copy. What replaces it is recorded once it is in place.
    public static func backup(_ source: URL, into folder: URL) throws -> URL {
        try BackupStore(root: folder).backUp(source).backup
    }
}
