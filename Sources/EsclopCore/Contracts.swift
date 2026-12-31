// SPDX-License-Identifier: GPL-3.0-or-later
//
// The contract every module builds against. Optimisers implement `OptimisationEngine`;
// pipelines, the CLI, the MCP server and the app consume it. Keep this file small and stable:
// adding cases or fields is compatible; renaming them requires updating every consumer.

import Foundation
import UniformTypeIdentifiers

// MARK: - Media kinds and formats

public enum MediaKind: String, Codable, CaseIterable, Sendable {
    case image, video, pdf, audio

    public static func of(_ url: URL) -> MediaKind? {
        let ext = url.pathExtension.lowercased()
        if let type = UTType(filenameExtension: ext), let kind = of(type) { return kind }
        // A format L'Esclop writes that this macOS has no type for: Opus on macOS 15. Only the
        // extensions it writes (and Ogg's), not codec names such as .x265 or .avc.
        guard let format = OutputFormat(name: ext), format.fileExtension == ext || ["ogg", "oga"].contains(ext) else { return nil }
        return format.kind
    }

    public static func of(_ type: UTType) -> MediaKind? {
        if type.conforms(to: .pdf) { return .pdf }
        if type.conforms(to: .image) { return .image }
        if type.conforms(to: .movie) || type.conforms(to: .video) { return .video }
        if type.conforms(to: .audio) { return .audio }
        return nil
    }
}

/// Formats esclop can write. Raw values are the file extensions used on disk.
public enum OutputFormat: String, Codable, CaseIterable, Sendable {
    // images
    case jpeg, png, webp, avif, heic, jxl, gif, tiff, bmp
    // video
    case mp4, mov, webm, mkv, hevc, av1, gifVideo = "gif-video"
    // audio
    case mp3, aac, m4a, flac, wav, opus, aiff
    // documents
    case pdf

    public var kind: MediaKind {
        switch self {
        case .jpeg, .png, .webp, .avif, .heic, .jxl, .gif, .tiff, .bmp: return .image
        case .mp4, .mov, .webm, .mkv, .hevc, .av1, .gifVideo: return .video
        case .mp3, .aac, .m4a, .flac, .wav, .opus, .aiff: return .audio
        case .pdf: return .pdf
        }
    }

    /// The extension written on disk. Codec-named cases live in a container: `hevc` and `av1` in
    /// MP4, `aac` in M4A, and `gifVideo` (a video turned into an animated GIF) in GIF.
    public var fileExtension: String {
        switch self {
        case .hevc, .av1: return "mp4"
        case .aac: return "m4a"
        case .gifVideo: return "gif"
        default: return rawValue
        }
    }

    public var utType: UTType? { UTType(filenameExtension: fileExtension) }

    /// Accepts raw values and common aliases (`jpg`, `tif`, `h265`, `x265`, `ogg`, `aif`...).
    public init?(name: String) {
        let lowered = name.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        if let format = OutputFormat(rawValue: lowered) {
            self = format
            return
        }
        switch lowered {
        case "jpg", "jpe": self = .jpeg
        case "tif": self = .tiff
        case "heif": self = .heic
        case "h265", "x265", "hvc1": self = .hevc
        case "m4v", "h264", "avc": self = .mp4
        case "qt": self = .mov
        case "ogg", "oga": self = .opus
        case "wave": self = .wav
        case "aif", "aifc": self = .aiff
        case "gifvideo": self = .gifVideo
        default: return nil
        }
    }
}

// MARK: - Quality

/// How hard to compress. `normal` keeps changes visually lossless; `aggressive` trades visible
/// quality for size. `factor` is 0...100 where higher means smaller files, mirroring the slider.
public struct CompressionQuality: Codable, Hashable, Sendable {
    public enum Tier: String, Codable, CaseIterable, Sendable { case normal, aggressive, custom }

    public var tier: Tier
    public var factor: Int

    public init(tier: Tier, factor: Int) {
        self.tier = tier
        self.factor = max(0, min(100, factor))
    }

    public static let normal = CompressionQuality(tier: .normal, factor: 30)
    public static let aggressive = CompressionQuality(tier: .aggressive, factor: 64)
}

public enum VideoEncoder: String, Codable, CaseIterable, Sendable {
    case h264Software = "libx264"
    case h264VideoToolbox = "h264_videotoolbox"
    case hevcVideoToolbox = "hevc_videotoolbox"
    case hevcSoftware = "libx265"
    case av1 = "libsvtav1"
    case vp9 = "libvpx-vp9"
}

// MARK: - Geometry

public struct CropSize: Codable, Hashable, Sendable {
    public var width: Int?
    public var height: Int?
    public var longEdge: Int?
    /// "16:9", "1:1", "4:5"...
    public var aspectRatio: String?
    public var smart: Bool
    /// A free crop: the region to keep, in pixels of the upright image. `width`, `height` or
    /// `longEdge` then scale that region; `aspectRatio` and `smart` are ignored.
    public var rect: CropRect?

    public init(
        width: Int? = nil, height: Int? = nil, longEdge: Int? = nil, aspectRatio: String? = nil, smart: Bool = false,
        rect: CropRect? = nil
    ) {
        self.width = width
        self.height = height
        self.longEdge = longEdge
        self.aspectRatio = aspectRatio
        self.smart = smart
        self.rect = rect
    }
}

/// A region of an image in pixels, origin at the top left.
public struct CropRect: Codable, Hashable, Sendable {
    public var x: Int
    public var y: Int
    public var width: Int
    public var height: Int

    public init(x: Int, y: Int, width: Int, height: Int) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
}

// MARK: - Where the result goes

/// Pipelines and the CLI say where output lands. Templates accept `%f` (file name without
/// extension), `%e` (extension), `%d` (source directory) and `~`.
public enum OutputLocation: Codable, Hashable, Sendable {
    case inPlace          // overwrite, keeping a backup
    case sameFolder       // next to the source with a suffix
    case temporary        // esclop's temp folder
    case path(String)     // template or folder
}

// MARK: - Requests and results

/// Where a request came from. The app decides what each origin may do (an agent, for example,
/// never deletes originals without the setting that allows it).
public enum RequestOrigin: String, Codable, Sendable {
    case app, clipboard, dropZone, watchedFolder, hotkey, finder, cli, mcp, shortcuts
}

public struct OptimisationRequest: Codable, Identifiable, Sendable {
    public var id: UUID
    public var sources: [URL]
    public var origin: RequestOrigin
    public var quality: CompressionQuality
    public var format: OutputFormat?
    public var downscale: Double?          // 0.1...1.0
    public var crop: CropSize?
    public var targetBytes: Int?           // "fit under size"
    /// true removes EXIF, GPS and other metadata, false keeps it, nil follows the setting.
    public var stripMetadata: Bool?
    public var removeAudio: Bool
    public var playbackSpeed: Double?
    public var videoEncoder: VideoEncoder?
    public var pdfDPI: Int?
    public var location: OutputLocation
    public var pipeline: String?           // pipeline name; when set, the other fields are ignored
    public var showResultUI: Bool
    /// Frame rate ceiling for videos; frames above it are dropped. nil follows the settings.
    public var fpsCap: Double?
    /// Target video bitrate in kbit/s ("lower bitrate"). nil lets the quality decide.
    public var videoBitrateKbps: Int?
    /// Target audio bitrate in kbit/s for audio files and video soundtracks.
    public var audioBitrateKbps: Int?
    /// Loudness normalisation target in LUFS (for example -16). nil leaves loudness alone.
    public var loudnessLUFS: Double?
    /// Keep HDR (gain maps, PQ/HLG video) when the output format can carry it. nil follows the settings.
    public var keepHDR: Bool?
    /// true when `location` is the default where the job came from, not one chosen for this job:
    /// a result in another format then goes where the "Converted … go" setting for its kind says.
    /// nil or false keeps `location`.
    public var locationFromSettings: Bool?
    /// Originals protected across every step and retry of an Option-drop.
    package var protectedOriginals: ProtectedOriginals?
    /// The input of the pipeline this request is a step of.
    package var pipelineInput: PipelineInput?
    /// The only version of the source this request is for, when whoever asks has seen one: no result
    /// of another is placed anywhere. nil: the version there when the work begins.
    package var sourceVersion: FileVersion?
    /// The same for each of `sources`, by path, as they were when the person or agent asked: a job
    /// can wait for its turn, or for the app to start.
    package var askedVersions: [String: FileVersion]?
    /// Which of `sources`, by path, are copies made for an agent's workflow, not the person's files.
    package var workingCopies: [String]?
    /// Its results are never uploaded on their own: nobody can tell that the source is still the
    /// file the person means.
    package var staysHere: Bool?
    /// The source as an earlier result, a card or the clipboard knows it. Another file there by the
    /// time the job starts is worked on, but the result stays here (`staysHere`).
    package var knownVersion: FileVersion?
    /// The job's pipeline as it was when asked for, encoded, for the app to run and check instead of
    /// what its name stands for by then. Only on the way to the app.
    package var askedPipeline: Data?

    /// The request for one of its sources, held to the version it was asked for.
    package func asked(for source: URL) -> OptimisationRequest {
        guard let version = askedVersions?[source.path] else { return self }
        var one = self
        one.sourceVersion = version
        return one
    }
    /// Also try a PNG without transparency as JPEG and keep the JPEG when it is much smaller.
    /// nil follows the "adaptive image format" setting.
    public var adaptiveImageFormat: Bool?

    public init(
        id: UUID = UUID(), sources: [URL], origin: RequestOrigin, quality: CompressionQuality = .normal,
        format: OutputFormat? = nil, downscale: Double? = nil, crop: CropSize? = nil, targetBytes: Int? = nil,
        stripMetadata: Bool? = nil, removeAudio: Bool = false, playbackSpeed: Double? = nil,
        videoEncoder: VideoEncoder? = nil, pdfDPI: Int? = nil, location: OutputLocation = .inPlace,
        pipeline: String? = nil, showResultUI: Bool = true,
        fpsCap: Double? = nil, videoBitrateKbps: Int? = nil, audioBitrateKbps: Int? = nil,
        loudnessLUFS: Double? = nil, keepHDR: Bool? = nil, adaptiveImageFormat: Bool? = nil
    ) {
        self.fpsCap = fpsCap
        self.videoBitrateKbps = videoBitrateKbps
        self.audioBitrateKbps = audioBitrateKbps
        self.loudnessLUFS = loudnessLUFS
        self.keepHDR = keepHDR
        self.adaptiveImageFormat = adaptiveImageFormat
        self.id = id
        self.sources = sources
        self.origin = origin
        self.quality = quality
        self.format = format
        self.downscale = downscale
        self.crop = crop
        self.targetBytes = targetBytes
        self.stripMetadata = stripMetadata
        self.removeAudio = removeAudio
        self.playbackSpeed = playbackSpeed
        self.videoEncoder = videoEncoder
        self.pdfDPI = pdfDPI
        self.location = location
        self.pipeline = pipeline
        self.showResultUI = showResultUI
    }
}

public struct OptimisationResult: Codable, Identifiable, Sendable {
    public var id: UUID
    public var source: URL
    public var output: URL
    public var backup: URL?
    public var kind: MediaKind
    public var bytesBefore: Int
    public var bytesAfter: Int
    public var width: Int?
    public var height: Int?
    public var duration: TimeInterval?
    public var startedAt: Date
    public var finishedAt: Date
    public var steps: [String]             // human-readable log of what was applied
    /// Where the file can be fetched after an upload (its public link).
    public var link: URL?
    /// Where the request came from (a copied image, a dropped file, a watched folder, an agent),
    /// as the app and the CLI record it in the shared log; nil in lines written before 0.2.
    public var origin: RequestOrigin?
    /// The request that made it: every file of a multi-file job shares it, while `id` is this
    /// result's own. Nil in lines written before 0.2, where `id` was the request's.
    public var requestID: UUID?
    /// A pipeline left nothing to upload on its own: a filter stopped the file before the last step,
    /// whatever ran before it, or the file it ended with is gone. nil for any other result.
    public var leftNothing: Bool?
    /// The version put at `output`: the one an upload of this result sends, and the only one
    /// Restore replaces. In the log, not on the wire.
    package var placed: FileVersion?
    /// The version of `source` another run starts from, when there is no backup: the one it was made
    /// from, or the one left there when `output` is the same file. In the log (`ResultsLog`), not on the wire; nil in lines written before 0.2.4.
    package var madeFrom: FileVersion?
    /// Its request's `staysHere`: another run of this result is not uploaded on its own either. In
    /// the log, not on the wire.
    package var staysHere: Bool?

    private enum CodingKeys: String, CodingKey {
        case id, source, output, backup, kind, bytesBefore, bytesAfter, width, height, duration, startedAt, finishedAt
        case steps, link, origin, requestID, leftNothing
    }

    public init(
        id: UUID = UUID(), source: URL, output: URL, backup: URL? = nil, kind: MediaKind,
        bytesBefore: Int, bytesAfter: Int, width: Int? = nil, height: Int? = nil, duration: TimeInterval? = nil,
        startedAt: Date, finishedAt: Date, steps: [String] = [], link: URL? = nil, origin: RequestOrigin? = nil,
        requestID: UUID? = nil
    ) {
        self.id = id
        self.requestID = requestID
        self.source = source
        self.output = output
        self.backup = backup
        self.kind = kind
        self.bytesBefore = bytesBefore
        self.bytesAfter = bytesAfter
        self.width = width
        self.height = height
        self.duration = duration
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.steps = steps
        self.link = link
        self.origin = origin
    }

    public var savedBytes: Int { bytesBefore - bytesAfter }
    public var savedFraction: Double { bytesBefore > 0 ? Double(savedBytes) / Double(bytesBefore) : 0 }
}

// MARK: - Errors

public enum EsclopError: Error, Codable, Equatable, Sendable, CustomStringConvertible {
    case unsupportedFile(String)
    case fileNotFound(String)
    case toolMissing(String)
    case toolFailed(tool: String, exitCode: Int32, stderr: String)
    case alreadySmaller
    /// Unchanged, as `alreadySmaller`, and its metadata stays: with strip on, removing it would
    /// have made the file larger (a picture ImageIO must re-encode) or taken more than metadata (a
    /// Motion Photo's video), or the file cannot be followed to its end. Its code is `alreadySmaller`.
    case metadataKept
    case cancelled
    case notPermitted(String)
    case invalidPipeline(String)
    case invalidArgument(String)
    case appNotRunning
    /// A file of a kind L'Esclop handles that cannot be read: damaged, cut short or mislabelled.
    /// The tool's own output goes to the log, not into this message.
    case unreadable(kind: MediaKind)
    /// The file is left as it is, for the reason given: one sentence for people, from the engine
    /// ("Signed PDFs are left as they are, so their signatures stay valid."), shown as it is or
    /// translated.
    case leftAsIs(String)
    /// The result had a backup, but it is gone: removed by retention after `afterDays` days, or
    /// some other way when that is nil. `file` is the source path the backup was of.
    case backupRemoved(file: String, afterDays: Int?)
    /// A fit found nothing under `underBytes`: `smallest` is the smallest attempt, nil when no
    /// attempt came out smaller than the original.
    case cannotFit(underBytes: Int, smallest: Int?)
    /// The output format keeps every bit (FLAC, WAV…), so it has no size to aim at.
    // ponytail: like `leftAsIs` and `backupRemoved` before them, these two (and `metadataKept`) are new on the wire: an
    // `esclop mcp` process older than the app cannot decode a report that carries one. The app,
    // CLI and MCP server ship in one bundle. Trigger: a stale process seen failing on it; then
    // encode them as `.other` / `.invalidArgument`.
    case losslessCannotFit(format: String)
    case other(String)

    /// Nothing changed: already as small as it gets, or its metadata kept.
    public var isUnchanged: Bool { self == .alreadySmaller || self == .metadataKept }

    /// A file macOS or its permissions keep L'Esclop from reading (another app's container, a
    /// private folder, another user's file), as `notPermitted`: not "damaged". The card names
    /// the file.
    public static let noReadPermission = "L’Esclop has no permission to read this file."

    /// Someone changed or replaced the file after it was read for the job: the result is dropped,
    /// never put over the newer version. One sentence for people, translated by the app.
    public static let changedMeanwhile = EsclopError.other("The file changed while L’Esclop was working on it, so the new version was left as it is.")

    /// The same for a file of a workflow other than its input, such as a copy it made: running the
    /// workflow again would write over what someone did there.
    public static let otherFileChanged = EsclopError.other("Another file changed while the workflow was using it, so it was left as it is.")

    /// "This file isn’t a video L'Esclop can read. It may be damaged."
    public static func unreadableMessage(_ kind: MediaKind) -> String {
        switch kind {
        case .image: return "This file isn’t an image L’Esclop can read. It may be damaged."
        case .video: return "This file isn’t a video L’Esclop can read. It may be damaged."
        case .pdf: return "This file isn’t a PDF L’Esclop can read. It may be damaged."
        case .audio: return "This file isn’t audio L’Esclop can read. It may be damaged."
        }
    }

    public var description: String {
        switch self {
        case let .unsupportedFile(p): return "Unsupported file: \(p)"
        case let .fileNotFound(p): return "File not found: \(p)"
        case let .toolMissing(t): return "Missing tool: \(t)"
        case let .toolFailed(tool, code, stderr): return "\(tool) failed (\(code)): \(stderr)"
        case .alreadySmaller: return "The file is already as small as it gets"
        case .metadataKept: return "Metadata kept (removing it would enlarge or damage the file)"
        case .cancelled: return "Cancelled"
        case let .notPermitted(why): return "Not permitted: \(why)"
        case let .invalidPipeline(why): return "Invalid pipeline: \(why)"
        case let .invalidArgument(why): return "Invalid argument: \(why)"
        case .appNotRunning: return "The esclop app is not running"
        case let .unreadable(kind): return Self.unreadableMessage(kind)
        case let .leftAsIs(reason): return reason
        case let .backupRemoved(file, days?): return "The backup of \(file) was removed after \(days) \(days == 1 ? "day" : "days") (Settings → Advanced → Backups)"
        case let .backupRemoved(file, nil): return "The backup of \(file) is no longer there"
        case let .cannotFit(target, smallest):
            let size = { (bytes: Int) in ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file) }
            return "Could not fit under \(size(target)); the smallest attempt was \(smallest.map(size) ?? "nothing smaller than the original")"
        case let .losslessCannotFit(format): return "\(format) is lossless and cannot be fitted to a size"
        case let .other(msg): return msg
        }
    }
}

// MARK: - Progress

public struct OptimisationProgress: Codable, Sendable {
    public var requestID: UUID
    public var source: URL
    public var fraction: Double        // 0...1, or -1 when indeterminate
    public var message: String?

    public init(requestID: UUID, source: URL, fraction: Double, message: String? = nil) {
        self.requestID = requestID
        self.source = source
        self.fraction = fraction
        self.message = message
    }
}

// MARK: - Engine

/// What an optimiser does with one file. Implementations live in EsclopOptimisers.
/// Every method writes its result where `request.location` says and returns the outcome;
/// it never deletes the source unless the location is `.inPlace`, and then it keeps a backup.
public protocol OptimisationEngine: Sendable {
    func optimise(_ source: URL, request: OptimisationRequest, progress: @Sendable (OptimisationProgress) -> Void) async throws -> OptimisationResult
    func convert(_ source: URL, to format: OutputFormat, request: OptimisationRequest, progress: @Sendable (OptimisationProgress) -> Void) async throws -> OptimisationResult
    func downscale(_ source: URL, factor: Double, request: OptimisationRequest, progress: @Sendable (OptimisationProgress) -> Void) async throws -> OptimisationResult
    func crop(_ source: URL, to size: CropSize, request: OptimisationRequest, progress: @Sendable (OptimisationProgress) -> Void) async throws -> OptimisationResult
    func fit(_ source: URL, underBytes: Int, request: OptimisationRequest, progress: @Sendable (OptimisationProgress) -> Void) async throws -> OptimisationResult
    func stripMetadata(_ source: URL, request: OptimisationRequest) async throws -> OptimisationResult
    func supports(_ url: URL) -> Bool
}

package extension EsclopError {
    static let agentOverwriteMessage =
        "agents may not overwrite originals. Choose another output location, or allow it in Settings → Agents (esclop://settings/agents/allowOverwriteOriginals)"
}
