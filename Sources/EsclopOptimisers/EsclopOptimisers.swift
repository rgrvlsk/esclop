// SPDX-License-Identifier: GPL-3.0-or-later
//
// `EsclopEngine` is the one `OptimisationEngine` the app, the CLI, the MCP server and pipelines
// use. It resolves the request against the settings, sends the file to the engine for its kind
// (image, video, PDF, audio) and places the result where the request says. See docs/engines.md.

import EsclopCore
import Foundation
import PDFKit
import UniformTypeIdentifiers

/// Where a watermark sits.
public enum WatermarkCorner: String, Codable, CaseIterable, Sendable {
    case bottomRight, bottomLeft, topRight, topLeft, center
}

public struct EsclopEngine: OptimisationEngine {
    let env: EngineEnvironment

    public init() {
        self.init(settings: .shared)
    }

    /// Everything injectable, for tests and for the app (which may share one `EngineClient`).
    public init(
        settings: SettingsStore, tools: ToolLocator = .shared, backups: BackupStore = .shared,
        imageEngine: EngineClient = .shared, workRoot: URL = Paths.temporary.appendingPathComponent("work", isDirectory: true),
        kept: KeptOutputs? = nil
    ) {
        env = EngineEnvironment(settings: settings, tools: tools, backups: backups, images: imageEngine, workRoot: workRoot, kept: kept)
    }

    /// This engine for size estimates: it keeps the files it makes, and a job of the engine it
    /// comes from that would make the same file again takes that one.
    public func keepingOutputs() -> EsclopEngine {
        var env = env
        env.keepsOutputs = true
        return EsclopEngine(env: env)
    }

    private init(env: EngineEnvironment) { self.env = env }

    /// Deletes the files `keepingOutputs` kept.
    public func dropKeptOutputs() { env.kept?.removeAll() }

    // MARK: OptimisationEngine

    /// Applies everything the request asks for: format, crop, downscale, speed, frame rate,
    /// audio removal, bitrates, target size, compression.
    public func optimise(_ source: URL, request: OptimisationRequest, progress: @Sendable (OptimisationProgress) -> Void) async throws -> OptimisationResult {
        try await run(.optimise, source, request: request, progress: progress)
    }

    public func convert(_ source: URL, to format: OutputFormat, request: OptimisationRequest, progress: @Sendable (OptimisationProgress) -> Void) async throws -> OptimisationResult {
        var request = request
        request.format = format
        return try await run(.convert, source, request: request, progress: progress)
    }

    public func downscale(_ source: URL, factor: Double, request: OptimisationRequest, progress: @Sendable (OptimisationProgress) -> Void) async throws -> OptimisationResult {
        guard factor > 0, factor <= 1 else {
            throw EsclopError.invalidArgument("The downscale factor must be above 0 and at most 1, got \(factor)")
        }
        var request = request
        request.downscale = factor
        return try await run(.downscale, source, request: request, progress: progress)
    }

    public func crop(_ source: URL, to size: CropSize, request: OptimisationRequest, progress: @Sendable (OptimisationProgress) -> Void) async throws -> OptimisationResult {
        var request = request
        request.crop = size
        return try await run(.crop, source, request: request, progress: progress)
    }

    public func fit(_ source: URL, underBytes: Int, request: OptimisationRequest, progress: @Sendable (OptimisationProgress) -> Void) async throws -> OptimisationResult {
        guard underBytes > 0 else { throw EsclopError.invalidArgument("The target size must be above zero") }
        var request = request
        request.targetBytes = underBytes
        return try await run(.fit, source, request: request, progress: progress)
    }

    public func stripMetadata(_ source: URL, request: OptimisationRequest) async throws -> OptimisationResult {
        try await run(.strip, source, request: request, progress: { _ in })
    }

    public func supports(_ url: URL) -> Bool {
        guard let kind = MediaKind.of(url) else { return false }
        switch kind {
        case .image: return OutputFormat.of(url: url).map { $0.kind == .image } ?? false
        case .video, .audio, .pdf: return true
        }
    }

    // MARK: More operations

    /// Drops every audio track without re-encoding the video.
    public func removeAudio(_ source: URL, request: OptimisationRequest, progress: @Sendable (OptimisationProgress) -> Void = { _ in }) async throws -> OptimisationResult {
        try await perform(source, request: request, progress: progress) { plan, work, sink in
            guard try kind(of: source) == .video else { throw EsclopError.unsupportedFile("\(source.lastPathComponent) is not a video") }
            return try await VideoEngine(env: env).removeAudio(source, plan: plan, work: work, progress: sink)
        }
    }

    /// Resets the crop box of every page of a PDF.
    public func uncropPDF(_ source: URL, request: OptimisationRequest) async throws -> OptimisationResult {
        try await perform(source, request: request, progress: { _ in }) { _, work, _ in
            try PDFEngine(env: env).uncrop(source, work: work)
        }
    }

    /// Crops every page of a PDF to `aspectRatio` ("16:9", "4:3", "1.414") without recompressing.
    public func cropPDF(_ source: URL, aspectRatio: String, request: OptimisationRequest) async throws -> OptimisationResult {
        var request = request
        request.crop = CropSize(aspectRatio: aspectRatio)
        return try await run(.crop, source, request: request, progress: { _ in })
    }

    /// The encoder choices the bundled ffmpeg lacks (x264 and x265 in the LGPL build), from
    /// the one cached `ffmpeg -encoders` probe. Empty when there is no ffmpeg to ask.
    public static func missingVideoEncoders(tools: ToolLocator = .shared) async -> Set<VideoEncoder> {
        let encoders = await FFmpegCapabilities.shared.encoders(tools: tools)
        guard !encoders.isEmpty else { return [] }
        return Set(VideoEncoder.allCases.filter { !encoders.contains($0.rawValue) })
    }

    /// Optimises an image this process just made (an exported PDF page) where it is, when that
    /// makes it smaller, in its own format: no backup and no result record, since nothing is
    /// replaced that anyone had. On any failure the file stays as it was. Returns it with the
    /// version put there last, also when someone put another in its place: that one is not touched.
    @discardableResult
    public func optimiseNewImage(_ image: MadeFile) async -> MadeFile {
        let url = image.url
        guard let read = image.version, read == FileVersion(url), let work = try? WorkFolder(root: env.workRoot) else { return image }
        defer { work.remove() }
        let request = OptimisationRequest(sources: [url], origin: .cli, adaptiveImageFormat: false)
        let plan = Plan(operation: .optimise, request: request, env: env)
        guard let produced = try? await ImageEngine(env: env).process(url, plan: plan, work: work, progress: .none),
              OutputFormat.of(url: produced.url) == OutputFormat.of(url: url), fileSize(produced.url) < fileSize(url)
        else { return image }
        let staging = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).esclop-\(UUID().uuidString.prefix(8))")
        do {
            try FileManager.default.moveItem(at: produced.url, to: staging)
            return MadeFile(url: url, version: try Occupant(url, known: read).replace(with: staging))
        } catch {
            try? FileManager.default.removeItem(at: staging)
            return image
        }
    }

    /// Renders pages (1-based, all when nil) to PNG or JPEG files in `folder`, each optimised
    /// where it is. Without a format, a page that is one photo becomes a JPEG, others PNG.
    /// Returns the files in page order. `esclop pdf pages` and the pipelines both export here.
    public func extractPDFPages(_ source: URL, pages: [Int]? = nil, format: OutputFormat?, dpi: Double = 144, to folder: URL) async throws -> [MadeFile] {
        var written = try PDFEngine(env: env).extractPages(source, pages: pages, format: format, dpi: dpi, to: folder)
        for index in written.indices {
            // A cancelled export leaves no pages, as one that fails.
            if Task.isCancelled { break }
            written[index] = await optimiseNewImage(written[index])
        }
        if Task.isCancelled {
            for page in written { page.withdraw() }
            throw CancellationError()
        }
        return written
    }

    /// The centre of what Vision finds salient in an image, normalised with the origin at the top
    /// left; nil when it finds nothing. The same point a `smart` crop centres on, so the Crop
    /// tab's Smart framing shows the frame the engine would cut. Slow: call it off the main actor.
    public static func salientCentre(of url: URL) async -> CGPoint? {
        await ImageIOCodec.salientCenter(url)
    }

    /// Whether an audio (or video) file carries cover art.
    public func hasCoverArt(_ source: URL) async -> Bool {
        (try? await MediaInfo.probe(source, tools: env.tools))?.hasCoverArt ?? false
    }

    /// Writes an audio file's cover art into `folder` as `<name> cover.jpg` (`.png` for any other
    /// kind of picture), under the next free name, as the file holds it: the app optimises it as
    /// a result of its own. Nothing is written when the file has no cover. `name` stands for the
    /// source's own (a kept original's backup has another).
    public func extractCover(_ source: URL, to folder: URL, name: String? = nil) async throws -> URL {
        let info = try await MediaInfo.probe(source, tools: env.tools)
        guard let index = info.streams.firstIndex(where: { $0.type == "video" && $0.attachedPicture }) else {
            // A fixed sentence, so the app shows it in its language; the notice names the file.
            throw EsclopError.other("The file has no cover art.")
        }
        // ffprobe lists every stream in file order, so the position is the stream's index.
        let jpeg = info.streams[index].codec == "mjpeg"
        let ext = jpeg ? "jpg" : "png"
        let work = try WorkFolder(root: env.workRoot)
        defer { work.remove() }
        let staged = work.file("cover.\(ext)")
        try await ProcessRunner.run(.ffmpeg, [
            "-v", "error", "-nostdin", "-i", source.path, "-map", "0:\(index)", "-frames:v", "1",
            "-c:v", jpeg || info.streams[index].codec == "png" ? "copy" : "png", "-y", staged.path,
        ], locator: env.tools)
        try Paths.ensure(folder)
        let target = OutputLocation.unique(folder.appendingPathComponent("\(name ?? source.deletingPathExtension().lastPathComponent) cover.\(ext)"))
        try FileManager.default.moveToFree(staged, to: target)
        return target
    }

    /// Re-encodes a video (or audio file) at `kbps` kbit/s.
    public func lowerBitrate(_ source: URL, kbps: Int, request: OptimisationRequest, progress: @Sendable (OptimisationProgress) -> Void) async throws -> OptimisationResult {
        guard kbps > 0 else { throw EsclopError.invalidArgument("The bitrate must be above zero") }
        var request = request
        if try kind(of: source) == .audio {
            request.audioBitrateKbps = kbps
        } else {
            request.videoBitrateKbps = kbps
        }
        return try await run(.optimise, source, request: request, progress: progress)
    }

    /// Drops frames above `fps`.
    public func capFrameRate(_ source: URL, fps: Int, request: OptimisationRequest, progress: @Sendable (OptimisationProgress) -> Void) async throws -> OptimisationResult {
        guard fps > 0 else { throw EsclopError.invalidArgument("The frame rate must be above zero") }
        var request = request
        request.fpsCap = Double(fps)
        return try await run(.optimise, source, request: request, progress: progress)
    }

    /// Normalises the loudness of an audio file or a video's soundtrack to `lufs` (e.g. -16).
    public func normalizeLoudness(_ source: URL, lufs: Double, request: OptimisationRequest, progress: @Sendable (OptimisationProgress) -> Void) async throws -> OptimisationResult {
        guard (-70 ... -5).contains(lufs) else { throw EsclopError.invalidArgument("Loudness must be between -70 and -5 LUFS") }
        var request = request
        request.loudnessLUFS = lufs
        return try await run(.optimise, source, request: request, progress: progress)
    }

    /// Plays a video or audio file `factor` times faster. `keepFrames` nil follows the setting.
    public func changeSpeed(_ source: URL, factor: Double, keepFrames: Bool? = nil, request: OptimisationRequest, progress: @Sendable (OptimisationProgress) -> Void) async throws -> OptimisationResult {
        guard factor > 0, factor <= 100 else { throw EsclopError.invalidArgument("The speed factor must be above 0 and at most 100") }
        var request = request
        request.playbackSpeed = factor
        return try await run(.optimise, source, request: request, progress: progress) { $0.keepFrames = keepFrames }
    }

    /// Lays `image` over a picture or video, `scale` of its width, 20 px from the chosen edge.
    public func watermark(
        _ source: URL, image: URL, position: WatermarkCorner = .bottomRight, opacity: Double = 1, scale: Double = 0.15,
        request: OptimisationRequest, progress: @Sendable (OptimisationProgress) -> Void
    ) async throws -> OptimisationResult {
        guard fileExists(image) else { throw EsclopError.fileNotFound(image.path) }
        guard scale > 0, scale <= 1 else { throw EsclopError.invalidArgument("The watermark scale must be above 0 and at most 1") }
        let mark = Watermark(image: image, position: position, opacity: opacity, scale: scale)
        let kind = try kind(of: source)
        guard kind == .image || kind == .video else {
            throw EsclopError.unsupportedFile("Watermarks go on images and videos")
        }
        return try await perform(source, request: request, progress: progress) { plan, work, sink in
            var plan = plan
            plan.watermark = mark
            return kind == .image
                ? try await ImageEngine(env: env).watermark(source, plan: plan, watermark: mark, work: work, progress: sink)
                : try await VideoEngine(env: env).process(source, plan: plan, work: work, progress: sink)
        }
    }

    /// The DPI stops PDF optimisation snaps to, high to low.
    public static var pdfDPIStops: [Int] { PDFEngine.dpiStops }

    /// What the image engine says it can do, or nil when it is missing.
    public func imageEngineCapabilities() async -> EngineCapabilities? {
        await env.images.capabilitiesIfAvailable()
    }

    // MARK: Dispatch

    func kind(of source: URL) throws -> MediaKind {
        if let kind = MediaKind.of(source) { return kind }
        // No or wrong extension: look at the content.
        if ImageInfo.probe(source) != nil { return .image }
        if PDFDocument(url: source) != nil { return .pdf }
        throw Self.readRefusal(source) ?? EsclopError.unsupportedFile(source.lastPathComponent)
    }

    /// `noReadPermission` when the file is there but L'Esclop may not read it. Asked only after a
    /// failure, so the read itself still lets macOS ask for a protected folder.
    static func readRefusal(_ source: URL) -> EsclopError? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: source.path), !fm.isReadableFile(atPath: source.path) else { return nil }
        return .notPermitted(EsclopError.noReadPermission)
    }

    private func run(
        _ operation: Operation, _ source: URL, request: OptimisationRequest, progress: @Sendable (OptimisationProgress) -> Void,
        adjust: @escaping @Sendable (inout Plan) -> Void = { _ in }
    ) async throws -> OptimisationResult {
        let kind = try kind(of: source)
        let operation = operation == .optimise && request.targetBytes != nil ? .fit : operation

        if operation == .fit, let target = request.targetBytes, request.format == nil, request.crop == nil,
           request.downscale == nil, fileSize(source) <= target
        {
            try checkPermission(request, source: source)
            return try alreadyUnder(source, target: target, kind: kind, request: request)
        }

        let read = request.sourceVersion ?? FileVersion(source)
        do {
            return try await dispatch(operation, kind, source, request: request, progress: progress, adjust: adjust)
        } catch EsclopError.alreadySmaller where operation != .strip {
            // With strip on, a file that cannot get smaller still loses its location, camera,
            // author and dates: the strip is the result, the same size or a little smaller.
            guard try await stripsWhenUnchanged(source, kind: kind, request: request) else { throw EsclopError.alreadySmaller }
            return try await stripUnchanged(
                source, read: read, kind: kind, request: request, limit: request.targetBytes ?? fileSize(source) + fileSize(source) / 100,
                progress: progress
            )
        }
    }

    /// Strips a file that is otherwise left as it is, in the version `read` that was found so. `metadataKept` when that takes more than
    /// `limit` bytes.
    private func stripUnchanged(
        _ source: URL, read: FileVersion?, kind: MediaKind, request: OptimisationRequest, limit: Int,
        progress: @Sendable (OptimisationProgress) -> Void
    ) async throws -> OptimisationResult {
        try await perform(source, read: read, request: request, operation: .strip, progress: progress) { _, work, _ in
            let produced = switch kind {
            case .image: try await ImageEngine(env: env).stripMetadata(source, work: work)
            case .video: try await VideoEngine(env: env).stripMetadata(source, work: work)
            case .audio: try await AudioEngine(env: env).stripMetadata(source, work: work, keepsCover: true)
            // An optimise keeps the title readers show.
            case .pdf: try await PDFEngine(env: env).stripMetadata(source, work: work, keepTitle: true)
            }
            // ponytail: a picture ImageIO must re-encode to strip (TIFF, BMP, a HEIF the item
            // parser does not read) can come out several times larger. Nobody asked for that
            // size here, so it stays unchanged, metadata and all, and says so; Remove metadata
            // itself still re-encodes. Widen the HEIF parser if such a photo turns up.
            guard fileSize(produced.url) <= limit else { throw EsclopError.metadataKept }
            return produced
        }
    }

    /// Whether `request` strips `source` and it carries something a strip removes. Audio strips
    /// only when asked (the setting is for pictures, video and PDF), as `AudioEngine` does.
    /// `metadataKept` for a picture that would lose more: nobody asked for that here, and Remove
    /// metadata itself still does it.
    private func stripsWhenUnchanged(_ source: URL, kind: MediaKind, request: OptimisationRequest) async throws -> Bool {
        let strip = kind == .audio ? request.stripMetadata == true : Plan(operation: .optimise, request: request, env: env).strip
        guard strip else { return false }
        switch kind {
        case .image:
            switch try await ImageEngine(env: env).privateData(source) {
            case .removable: return true
            case .attached, .unreadable: throw EsclopError.metadataKept
            case .none: return !ImageIOCodec.personalMetadata(source).isEmpty
            }
        case .video, .audio: return await (try? MediaInfo.probe(source, tools: env.tools))?.personalTags.isEmpty == false
        case .pdf: return PDFEngine.hasPersonalMetadata(source)
        }
    }

    private func dispatch(
        _ operation: Operation, _ kind: MediaKind, _ source: URL, request: OptimisationRequest,
        progress: @Sendable (OptimisationProgress) -> Void, adjust: @escaping @Sendable (inout Plan) -> Void
    ) async throws -> OptimisationResult {
        try await perform(source, request: request, operation: operation, progress: progress) { plan, work, sink in
            var plan = plan
            adjust(&plan)
            let closings = env.kept?.closings ?? 0
            // An estimate made this very file: place it instead of encoding again.
            let key = env.kept.flatMap { env.keepsOutputs || !$0.isEmpty ? KeptOutputs.Key(source, kind: kind, plan: plan, env: env) : nil }
            if let key, let ready = env.kept?.copy(for: key, into: work) { return ready }
            let produced = try await produce(operation, kind, source, request: request, plan: plan, work: work, sink: sink)
            // The key was read before the encode: one of a source or a setting that changed since is not kept.
            if env.keepsOutputs, let key, !Task.isCancelled, KeptOutputs.Key(source, kind: kind, plan: plan, env: env) == key {
                env.kept?.keep(produced, for: key, closings: closings)
            }
            return produced
        }
    }

    private func produce(
        _ operation: Operation, _ kind: MediaKind, _ source: URL, request: OptimisationRequest, plan: Plan, work: WorkFolder, sink: ProgressSink
    ) async throws -> Produced {
        let target = plan.format
        switch (kind, operation) {
        case (_, .strip):
            switch kind {
            case .image: return try await ImageEngine(env: env).stripMetadata(source, work: work)
            case .video: return try await VideoEngine(env: env).stripMetadata(source, work: work)
            case .audio: return try await AudioEngine(env: env).stripMetadata(source, work: work)
            case .pdf: return try await PDFEngine(env: env).stripMetadata(source, work: work)
            }
        case (.image, _) where target?.kind == .video:
            // Animated GIF to MP4/WebM/MOV goes through ffmpeg.
            let video = VideoEngine(env: env)
            return operation == .fit
                ? try await video.fit(source, under: request.targetBytes ?? 0, plan: plan, work: work, progress: sink)
                : try await video.process(source, plan: plan, work: work, progress: sink)
        case (.image, .fit):
            return try await ImageEngine(env: env).fit(source, under: request.targetBytes ?? 0, plan: plan, work: work, progress: sink)
        case (.image, _):
            return try await ImageEngine(env: env).process(source, plan: plan, work: work, progress: sink)
        case (.video, .fit):
            return try await VideoEngine(env: env).fit(source, under: request.targetBytes ?? 0, plan: plan, work: work, progress: sink)
        case (.video, _):
            return try await VideoEngine(env: env).process(source, plan: plan, work: work, progress: sink)
        case (.audio, .fit):
            return try await AudioEngine(env: env).fit(source, under: request.targetBytes ?? 0, plan: plan, work: work, progress: sink)
        case (.audio, _):
            return try await AudioEngine(env: env).process(source, plan: plan, work: work, progress: sink)
        case (.pdf, .fit):
            return try await PDFEngine(env: env).fit(source, under: request.targetBytes ?? 0, plan: plan, work: work, progress: sink)
        case (.pdf, _):
            return try await PDFEngine(env: env).process(source, plan: plan, work: work, progress: sink)
        }
    }

    private func perform(
        _ source: URL, read: FileVersion? = nil, request: OptimisationRequest, operation: Operation = .optimise,
        progress: @Sendable (OptimisationProgress) -> Void,
        body: @escaping @Sendable (Plan, WorkFolder, ProgressSink) async throws -> Produced
    ) async throws -> OptimisationResult {
        guard fileExists(source) else { throw EsclopError.fileNotFound(source.path) }
        try checkPermission(request, source: source)
        // Before anything reads the file: a result is only for the version it was made from.
        let read = read ?? request.sourceVersion ?? FileVersion(source)
        let kind = try kind(of: source)
        let started = Date()
        let plan = Plan(operation: operation, request: request, env: env)
        let work = try WorkFolder(root: env.workRoot)
        defer { work.remove() }
        // The caller's progress closure is not escaping, and engines report from pipe handlers
        // on other threads. Events go through a stream and are delivered from this task only.
        let (events, continuation) = AsyncStream<OptimisationProgress>.makeStream(bufferingPolicy: .bufferingNewest(64))
        let sink = ProgressSink(requestID: request.id, source: source) { continuation.yield($0) }
        let env = self.env
        async let outcome: OptimisationResult = {
            defer { continuation.finish() }
            sink(0)
            let produced = try await body(plan, work, sink)
            try Task.checkCancellation()
            let result = try ResultWriter.place(produced, source: source, kind: kind, request: request, started: started, read: read, env: env)
            sink(1)
            return result
        }()
        for await event in events {
            progress(event)
        }
        do {
            return try await outcome
        } catch {
            // Whichever tool failed, a source L'Esclop may not read is the reason to give.
            if let refusal = Self.readRefusal(source) { throw refusal }
            // So is a file that changed under the tools ("damaged", "already as small as it gets").
            if !Task.isCancelled, let read, let now = FileVersion(source), now != read { throw EsclopError.changedMeanwhile }
            throw error
        }
    }

    /// The file already fits: nothing to encode. In place it stays untouched; elsewhere a copy
    /// lands where asked.
    private func alreadyUnder(_ source: URL, target: Int, kind: MediaKind, request: OptimisationRequest) throws -> OptimisationResult {
        let started = Date()
        let read = request.sourceVersion ?? FileVersion(source)
        let bytes = fileSize(source)
        guard bytes <= target else { throw EsclopError.changedMeanwhile }
        var output = source
        var placed = read
        var backup: URL?
        if request.location != .inPlace {
            let destination = request.location.destination(
                for: source, extension: source.pathExtension,
                sameFolderTemplate: env.value(EsclopSettings.sameFolderNameTemplate)
            )
            // A template naming the source itself leaves it as it is.
            if !isSameName(destination, source) {
                let fm = FileManager.default
                if case .path = request.location { try OutputLocation.checkExtension(of: destination, matches: source.pathExtension) }
                try request.protectedOriginals?.checkWrite(to: destination)
                try Paths.ensure(destination.deletingLastPathComponent())
                let there = Occupant(destination, known: request.pipelineInput?.known(at: destination))
                let original = request.pipelineInput?.original(at: destination) ?? destination
                let overInput = request.pipelineInput.map { isSameName($0.url, destination) } == true
                let overwritten = there.version == nil ? nil : try env.backups.backUp(original, requestID: request.id)
                let staging = destination.deletingLastPathComponent()
                    .appendingPathComponent(".\(destination.lastPathComponent).esclop-\(UUID().uuidString.prefix(8))")
                do {
                    try fm.copyItem(at: source, to: staging)
                    try read?.checkStillThere(source)
                    // Apart: as the argument of `?.` it would not run without a pipeline.
                    placed = try there.replace(with: staging)
                    request.pipelineInput?.wrote(placed, at: destination)
                } catch {
                    try? fm.removeItem(at: staging)
                    if let overwritten { try? env.backups.delete(overwritten) }
                    throw error
                }
                output = destination
                if overInput { backup = overwritten?.backup }
            }
        }
        var result = OptimisationResult(
            source: source, output: output, backup: backup, kind: kind, bytesBefore: bytes, bytesAfter: bytes,
            startedAt: started, finishedAt: Date(), steps: ["Already under \(ByteFormat.string(target))"], requestID: request.id
        )
        result.placed = placed
        return result
    }

    /// Agents (MCP) only overwrite originals when the person allowed it. Checked here to fail
    /// early, and again when the result is placed (a template can resolve to the source).
    private func checkPermission(_ request: OptimisationRequest, source: URL) throws {
        guard request.origin == .mcp, !env.value(EsclopSettings.allowOverwriteOriginals) else { return }
        let overwrites: Bool
        switch request.location {
        case .inPlace: overwrites = true
        case .path:
            overwrites = request.location.destination(for: source, extension: source.pathExtension)
                .standardizedFileURL.path == source.standardizedFileURL.path
        default: overwrites = false
        }
        if overwrites { throw EsclopError.notPermitted(ResultWriter.agentOverwriteMessage) }
    }
}
