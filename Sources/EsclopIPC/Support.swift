// SPDX-License-Identifier: GPL-3.0-or-later
//
// Small helpers the CLI and the MCP server share: data locations, the recent-results log, path
// and size parsing, result summaries, and running a helper process with a timeout.

import EsclopCore
import Foundation
import os

// MARK: - Locations

/// Where the CLI and MCP server read and write their data. `ESCLOP_SUPPORT_DIR` moves all of it
/// (tests use a temporary folder); `ESCLOP_PIPELINES_DIR` moves only the pipelines.
public struct EsclopLocations: Sendable, Hashable {
    public var support: URL
    public var pipelines: URL
    public var backups: URL
    public var logs: URL
    public var recentResults: URL { support.appendingPathComponent("recent-results.jsonl") }

    public init(support: URL, pipelines: URL? = nil, backups: URL? = nil, logs: URL? = nil) {
        self.support = support
        self.pipelines = pipelines ?? support.appendingPathComponent("pipelines", isDirectory: true)
        self.backups = backups ?? support.appendingPathComponent("backups", isDirectory: true)
        self.logs = logs ?? support.appendingPathComponent("logs", isDirectory: true)
    }

    public static func current(environment: [String: String] = ProcessInfo.processInfo.environment) -> EsclopLocations {
        var locations = EsclopLocations(support: Paths.applicationSupport(environment: environment))
        if let pipelines = environment["ESCLOP_PIPELINES_DIR"], !pipelines.isEmpty {
            locations.pipelines = URL(fileURLWithPath: (pipelines as NSString).expandingTildeInPath, isDirectory: true)
        }
        return locations
    }
}

// MARK: - Recent results

/// Results of jobs the CLI and MCP server ran, newest last, one JSON object per line. The app may
/// append its own; readers de-duplicate by result id, the newest line winning. Cleared results
/// (`redactAll`) stay as their sizes and dates alone, so the saving still counts them; `recent`
/// never returns them. A withdrawn result (restored, or replaced by a re-run of its card) gets a
/// line of its sizes marked `withdrawn`: wherever that line is, the result no longer counts and
/// `recent` skips it, so a batch that appends its results again at its end does not revive one.
public struct ResultsLog: Sendable {
    public let url: URL
    public var keep: Int
    /// Appends between two trims; the first append in a process trims too.
    public var trimEvery: Int
    /// ponytail: no line is shorter than this (a cleared one is about 130 bytes), so a log under
    /// `keep * 2` of them cannot need a trim and is not read. Raise it if lines get shorter.
    static let shortestLine = 100

    public init(url: URL, keep: Int = 500, trimEvery: Int = 100) {
        self.url = url
        self.keep = keep
        self.trimEvery = trimEvery
    }

    /// Every read and write in this process, in order: an append the app hands off is in the
    /// file before any later read, restore or clear here looks at it.
    private static let queue = DispatchQueue(label: "dev.esclop.results-log")
    /// Appends since the last trim, per log file. Only touched on `queue`.
    private final class TrimCounts: @unchecked Sendable { var counts: [String: Int] = [:] }
    private static let trimCounts = TrimCounts()

    /// Appends the results, after a line withdrawing each of `withdrawing`. With `wait: false`
    /// the write happens on a background queue (the app's main actor does not wait for the
    /// lock or the disk); a process that exits soon after, like the CLI, waits.
    public func append(_ results: [OptimisationResult], withdrawing withdrawn: [OptimisationResult] = [], wait: Bool = true) {
        guard !results.isEmpty || !withdrawn.isEmpty else { return }
        let encoder = JSONCoding.wireEncoder()
        var data = Data()
        for result in withdrawn {
            var saving = Saving(result)
            saving.withdrawn = true
            guard let line = try? encoder.encode(saving) else { continue }
            data.append(line)
            data.append(0x0A)
        }
        for result in results {
            guard let line = try? encoder.encode(Line(result: result)) else { continue }
            data.append(line)
            data.append(0x0A)
        }
        let write: @Sendable () -> Void = { [self, data] in
            do {
                try locked {
                    if !FileManager.default.fileExists(atPath: url.path) {
                        FileManager.default.createFile(atPath: url.path, contents: nil)
                    }
                    let handle = try FileHandle(forWritingTo: url)
                    defer { try? handle.close() }
                    try handle.seekToEnd()
                    try handle.write(contentsOf: data)
                    // ponytail: the trim reads the whole log; on a schedule, not on every append.
                    let count = Self.trimCounts.counts[url.path].map { $0 + 1 } ?? trimEvery
                    if count >= trimEvery, try handle.offset() > UInt64(keep * 2 * Self.shortestLine) { trimIfNeeded() }
                    Self.trimCounts.counts[url.path] = count >= trimEvery ? 0 : count
                }
            } catch {
                Log.core.error("Could not add to \(url.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .private)")
            }
        }
        if wait { Self.queue.sync(execute: write) } else { Self.queue.async(execute: write) }
    }

    /// The app, the CLI and the MCP server all write the log: an append, a trim and a clear each
    /// hold an exclusive lock on `<log>.lock`, so none writes into a file another is replacing,
    /// and a trim never puts back names a clear just removed. Without the lock nothing changes.
    private func locked<T>(_ body: () throws -> T) throws -> T {
        try Paths.ensure(url.deletingLastPathComponent())
        let descriptor = open(url.path + ".lock", O_CREAT | O_RDWR, 0o644)
        guard descriptor >= 0 else { throw EsclopError.other("Could not open the lock for \(url.lastPathComponent) (errno \(errno))") }
        defer { close(descriptor) }
        var result = flock(descriptor, LOCK_EX)
        while result != 0, errno == EINTR { result = flock(descriptor, LOCK_EX) }
        guard result == 0 else { throw EsclopError.other("Could not lock \(url.lastPathComponent) (errno \(errno))") }
        defer { flock(descriptor, LOCK_UN) }
        return try body()
    }

    /// The log's lines; none when there is no log yet.
    private func lines() throws -> [Data.SubSequence] {
        do {
            return try Data(contentsOf: url).split(separator: 0x0A)
        } catch CocoaError.fileReadNoSuchFile {
            return []
        }
    }

    /// Newest first. Waits for the log's queue and reads the whole file: call it off the main actor.
    public func recent(limit: Int) -> [OptimisationResult] {
        guard let lines = Self.queue.sync(execute: { try? lines() }) else { return [] }
        let decoder = JSONCoding.wireDecoder()
        // Each line is decoded at most once: the withdrawn ones, found by their bytes, for their
        // ids; then the newest of the others as results, until there are `limit`.
        let isWithdrawn = { (line: Data.SubSequence) in line.range(of: Self.withdrawnMark) != nil }
        var seen = Set(lines.lazy.filter(isWithdrawn).compactMap { line in
            (try? decoder.decode(Saving.self, from: Data(line))).flatMap { $0.withdrawn == true ? $0.id : nil }
        })
        var results: [OptimisationResult] = []
        for line in lines.reversed() where !isWithdrawn(line) {
            guard let result = try? decoder.decode(Line.self, from: Data(line)).result, seen.insert(result.id).inserted else { continue }
            results.append(result)
            if results.count >= limit { break }
        }
        return results
    }

    /// How `wireEncoder` writes a withdrawn line's mark. A name cannot hold it: its quotes would be
    /// escaped.
    private static let withdrawnMark = Data(#""withdrawn":true"#.utf8)

    /// A result as the log keeps it: with what only another run of it needs.
    private struct Line: Codable {
        var result: OptimisationResult

        private enum CodingKeys: String, CodingKey { case placed, madeFrom, staysHere }

        init(result: OptimisationResult) { self.result = result }

        init(from decoder: any Decoder) throws {
            result = try OptimisationResult(from: decoder)
            let container = try decoder.container(keyedBy: CodingKeys.self)
            result.placed = try? container.decodeIfPresent(FileVersion.self, forKey: .placed)
            result.madeFrom = try? container.decodeIfPresent(FileVersion.self, forKey: .madeFrom)
            result.staysHere = try? container.decodeIfPresent(Bool.self, forKey: .staysHere)
        }

        func encode(to encoder: any Encoder) throws {
            try result.encode(to: encoder)
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encodeIfPresent(result.placed, forKey: .placed)
            try container.encodeIfPresent(result.madeFrom, forKey: .madeFrom)
            try container.encodeIfPresent(result.staysHere, forKey: .staysHere)
        }
    }

    /// What one line says about the saving, whether a whole result or a cleared one.
    public struct Saving: Codable, Sendable, Equatable {
        public var id: UUID
        public var kind: MediaKind
        public var bytesBefore: Int
        public var bytesAfter: Int
        public var finishedAt: Date
        /// Present, and true, on a cleared line: no name, no path.
        public var redacted: Bool?
        /// Present, and true, when the result no longer stands: it was restored, or a re-run of
        /// its card replaced it. Its date stays the result's, so a trim keeps or drops both.
        public var withdrawn: Bool?

        public init(id: UUID, kind: MediaKind, bytesBefore: Int, bytesAfter: Int, finishedAt: Date, redacted: Bool? = nil, withdrawn: Bool? = nil) {
            self.id = id
            self.kind = kind
            self.bytesBefore = bytesBefore
            self.bytesAfter = bytesAfter
            self.finishedAt = finishedAt
            self.redacted = redacted
            self.withdrawn = withdrawn
        }

        init(_ result: OptimisationResult) {
            self.init(id: result.id, kind: result.kind, bytesBefore: result.bytesBefore, bytesAfter: result.bytesAfter, finishedAt: result.finishedAt)
        }
    }

    /// Each result's sizes and when it finished, newest first, cleared ones included, withdrawn
    /// ones left out. Decoded once per version of the file (its size and date), so opening the
    /// menu again reads nothing new.
    public func savings() -> [Saving] {
        Self.queue.sync {
            let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
            let version = SavingsCache.Version(size: (attributes?[.size] as? NSNumber)?.intValue ?? 0, modified: attributes?[.modificationDate] as? Date)
            if let cached = Self.savingsCache.entries[url.path], cached.version == version { return cached.savings }
            guard let lines = try? lines() else { return [] }
            let decoder = JSONCoding.wireDecoder()
            let all = lines.reversed().compactMap { try? decoder.decode(Saving.self, from: Data($0)) }
            var seen = Set(all.filter { $0.withdrawn == true }.map(\.id))
            let savings = all.filter { seen.insert($0.id).inserted }
            Self.savingsCache.entries[url.path] = (version, savings)
            return savings
        }
    }

    /// The last `savings()` per log file. Only touched on `queue`.
    private final class SavingsCache: @unchecked Sendable {
        struct Version: Equatable {
            var size: Int
            var modified: Date?
        }

        var entries: [String: (version: Version, savings: [Saving])] = [:]
    }

    private static let savingsCache = SavingsCache()

    /// Clears the names: every line keeps only its sizes, kind and date (`Saving`), written in
    /// one atomic step. The saving stays; no file name or path is left in the log. Backups are
    /// not touched. Readers of `recent` (the CLI, MCP, the app) skip cleared lines: they do not
    /// decode as a result. Throws, and changes nothing, when the log cannot be read or locked.
    public func redactAll() throws {
        try Self.queue.sync { try locked { try redactLocked() } }
    }

    private func redactLocked() throws {
        let lines = try lines()
        guard !lines.isEmpty else { return }
        let decoder = JSONCoding.wireDecoder(), encoder = JSONCoding.wireEncoder()
        var out = Data()
        for line in lines {
            guard var saving = try? decoder.decode(Saving.self, from: Data(line)) else { continue }
            saving.redacted = true
            out.append(try encoder.encode(saving))
            out.append(0x0A)
        }
        try out.write(to: url, options: .atomic)
    }

    /// Keeps the last `keep` lines, and every line from the last eight days, so the week's
    /// saving holds however many files a batch brought.
    private func trimIfNeeded() {
        guard let lines = try? lines(), lines.count > keep * 2 else { return }
        let decoder = JSONCoding.wireDecoder()
        let since = Date().addingTimeInterval(-8 * 86_400)
        // Oldest first: when even the oldest is from the last eight days, nothing can go, and the
        // file stays as it is instead of being rewritten.
        if let first = lines.first, let oldest = try? decoder.decode(Saving.self, from: Data(first)), oldest.finishedAt >= since { return }
        let firstKept = lines.count - keep
        var out = Data()
        for (index, line) in lines.enumerated()
        where index >= firstKept || ((try? decoder.decode(Saving.self, from: Data(line)))?.finishedAt ?? .distantPast) >= since {
            out.append(line)
            out.append(0x0A)
        }
        try? out.write(to: url, options: .atomic)
    }
}

// MARK: - Paths from people and agents

public enum PathInput {
    /// Accepts absolute and relative paths, `~`, and `file://` URLs.
    public static func url(_ raw: String, relativeTo base: URL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)) throws -> URL {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.count >= 2, let first = text.first, first == text.last, first == "\"" || first == "'" {
            text = String(text.dropFirst().dropLast())
        }
        guard !text.isEmpty else { throw EsclopError.invalidArgument("Empty path") }
        if text.lowercased().hasPrefix("file:") {
            guard let url = URL(string: text), url.isFileURL else { throw EsclopError.invalidArgument("Not a file URL: \(raw)") }
            return url.standardizedFileURL
        }
        if text.lowercased().hasPrefix("http://") || text.lowercased().hasPrefix("https://") {
            throw EsclopError.invalidArgument("\(raw) is a web address; download it first and pass the local file")
        }
        text = (text as NSString).expandingTildeInPath
        if text.hasPrefix("/") { return URL(fileURLWithPath: text).standardizedFileURL }
        return base.appendingPathComponent(text).standardizedFileURL
    }

    /// Expands folders into the media files inside them. Files pass through even when missing, so
    /// the job reports them; `extensions` (lowercase, no dot) filters what folders contribute. A
    /// folder's TypeScript is not its video (`MediaKind.isSourceText`), whatever `extensions` says.
    /// A link given by name goes through `resolvingLink`.
    /// ponytail: links inside a folder are still skipped, as before; follow them if asked.
    public static func expand(_ urls: [URL], recursive: Bool, extensions: Set<String> = []) -> [URL] {
        var out: [URL] = []
        let fm = FileManager.default
        for url in urls {
            var isDirectory: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue else {
                out.append(resolvingLink(url))
                continue
            }
            let keys: [URLResourceKey] = [.isRegularFileKey]
            let options: FileManager.DirectoryEnumerationOptions = recursive
                ? [.skipsHiddenFiles, .skipsPackageDescendants]
                : [.skipsHiddenFiles, .skipsSubdirectoryDescendants, .skipsPackageDescendants]
            guard let enumerator = fm.enumerator(at: url, includingPropertiesForKeys: keys, options: options) else { continue }
            var found: [URL] = []
            for case let file as URL in enumerator {
                guard (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
                let ext = file.pathExtension.lowercased()
                if !extensions.isEmpty, !extensions.contains(ext) { continue }
                if extensions.isEmpty, MediaKind.of(file) == nil { continue }
                if MediaKind.isSourceText(file) { continue }
                found.append(file.standardizedFileURL)
            }
            out.append(contentsOf: found.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending })
        }
        return out
    }

    /// The files as they are now, by path, also by the path a link of theirs leads to (`resolvingLink`).
    package static func versions(of files: [URL]) -> [String: FileVersion] {
        var versions: [String: FileVersion] = [:]
        for file in files {
            let version = FileVersion.asked(file)
            versions[file.path] = version
            versions[resolvingLink(file).path] = version
        }
        return versions
    }

    /// A link becomes the file it points at, so the result replaces that file and the link keeps
    /// pointing at it (the link's own size made every link "already as small"). Only when the
    /// target's name says its kind: a result named from `store/abc123` would be a new file beside
    /// it, so such a link stays a link, which the job refuses (`isLink`).
    public static func resolvingLink(_ url: URL) -> URL {
        guard isLink(url) else { return url }
        let target = url.resolvingSymlinksInPath()
        return MediaKind.of(target) == nil ? url : target
    }

    public static func isLink(_ url: URL) -> Bool {
        (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) != nil
    }

    /// A folder whose entries are all links, which `expand` does not follow.
    public static func holdsOnlyLinks(_ folder: URL) -> Bool {
        guard let entries = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: .skipsHiddenFiles),
              !entries.isEmpty
        else { return false }
        return entries.allSatisfy(isLink)
    }

    public static func onlyLinks(_ folder: URL) -> String {
        "\(folder.lastPathComponent) holds only links, and links inside a folder are not followed: give the links or their files by name"
    }

    /// What a job says of a link `resolvingLink` kept: translated by the app.
    public static let unnamedLink = "A link to a file L’Esclop cannot name: optimise the file itself."

    /// `~/...` instead of the home folder, for text people read.
    public static func abbreviate(_ url: URL) -> String { abbreviate(url.path) }

    public static func abbreviate(_ path: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if path == home { return "~" }
        if path.hasPrefix(home + "/") { return "~" + path.dropFirst(home.count) }
        return path
    }
}

// MARK: - Sizes

public enum ByteSize {
    /// `2MB`, `500 KB`, `1.5MiB`, `300000`, `2m`. KB/MB/GB are decimal, KiB/MiB/GiB binary.
    public static func parse(_ text: String) throws -> Int {
        let trimmed = text.trimmingCharacters(in: .whitespaces).lowercased()
        let number = trimmed.prefix { $0.isNumber || $0 == "." }
        let unit = trimmed.dropFirst(number.count).trimmingCharacters(in: .whitespaces)
        guard let value = Double(number), value > 0 else {
            throw EsclopError.invalidArgument("Expected a size like 2MB, 500KB or 300000, not \(text)")
        }
        let multipliers: [String: Double] = [
            "": 1, "b": 1, "byte": 1, "bytes": 1,
            "k": 1e3, "kb": 1e3, "kib": 1024, "m": 1e6, "mb": 1e6, "mib": 1_048_576,
            "g": 1e9, "gb": 1e9, "gib": 1_073_741_824,
        ]
        guard let multiplier = multipliers[unit] else {
            throw EsclopError.invalidArgument("Unknown size unit \(unit) in \(text); use B, KB, MB, GB, KiB, MiB or GiB")
        }
        guard let bytes = Int(exactly: (value * multiplier).rounded()) else {
            throw EsclopError.invalidArgument("Expected a size like 2MB, 500KB or 300000, not \(text)")
        }
        return bytes
    }

    /// `512 B`, `340 KB`, `1.2 MB`: decimal units like Finder, always with a dot.
    public static func format(_ bytes: Int) -> String {
        let value = Double(abs(bytes))
        let sign = bytes < 0 ? "-" : ""
        switch value {
        case ..<1000: return "\(sign)\(Int(value)) B"
        case ..<1e6: return sign + trimmed(value / 1e3) + " KB"
        case ..<1e9: return sign + trimmed(value / 1e6) + " MB"
        default: return sign + trimmed(value / 1e9) + " GB"
        }
    }

    private static func trimmed(_ value: Double) -> String {
        value >= 100 ? String(Int(value.rounded())) : String(format: "%.1f", locale: Locale(identifier: "en_US_POSIX"), value)
    }
}

// MARK: - Summaries

/// One result in the shape the CLI's `--json` and the MCP tools return.
public struct ResultSummary: Codable, Sendable, Hashable {
    public var id: UUID
    public var source: String
    public var output: String
    public var backup: String?
    public var kind: MediaKind
    public var bytesBefore: Int
    public var bytesAfter: Int
    public var savedBytes: Int
    /// 0...100, one decimal.
    public var savedPercent: Double
    public var width: Int?
    public var height: Int?
    public var duration: Double?
    public var seconds: Double
    public var steps: [String]
    public var finishedAt: Date
    /// The public link of an uploaded file.
    public var link: String?
    /// Where the job came from (`RequestOrigin`: cli, mcp, clipboard …); nil on lines from before 0.2.
    public var origin: String?

    public init(_ result: OptimisationResult) {
        id = result.id
        source = result.source.path
        output = result.output.path
        backup = result.backup?.path
        kind = result.kind
        bytesBefore = result.bytesBefore
        bytesAfter = result.bytesAfter
        savedBytes = result.savedBytes
        savedPercent = (result.savedFraction * 1000).rounded() / 10
        width = result.width
        height = result.height
        duration = result.duration
        link = result.link?.absoluteString
        seconds = (result.finishedAt.timeIntervalSince(result.startedAt) * 100).rounded() / 100
        steps = result.steps
        finishedAt = result.finishedAt
        origin = result.origin?.rawValue
    }

    /// The first step of a pipeline result whose filter stopped the file before any step ran.
    public static let filteredStep = "filtered: no step applied"

    /// The step of a pipeline result that lists one of its other outputs (a fork, extracted pages).
    public static func alsoWroteStep(_ file: URL) -> String { "also wrote \(file.path)" }

    /// A pipeline's filter stopped the file: nothing was done to it.
    public var skippedByFilter: Bool { steps.first == Self.filteredStep }

    /// `photo.png 1.2 MB → 340 KB (−72%) → ~/Desktop/photo-optimised.png`
    public var line: String {
        let name = URL(fileURLWithPath: source).lastPathComponent
        if let link { return "\(name) uploaded → \(link)" }
        if skippedByFilter { return "\(name) skipped by the filter" }
        var text = "\(name) \(ByteSize.format(bytesBefore)) → \(ByteSize.format(bytesAfter)) (\(Self.change(savedBytes, percent: savedPercent)))"
        if output != source { text += " → \(PathInput.abbreviate(output))" }
        return text
    }

    /// "−72%" for a saving, "+33.8%" for a file or total that grew. The sign follows the bytes:
    /// 100 bytes more on a megabyte rounds to `-0.0`, which still grew ("+0%").
    public static func change(_ savedBytes: Int, percent savedPercent: Double) -> String {
        savedBytes >= 0 ? "−\(percent(savedPercent))%" : "+\(percent(-savedPercent))%"
    }

    public static func percent(_ value: Double) -> String {
        value.rounded() == value ? String(Int(value)) : String(format: "%.1f", locale: Locale(identifier: "en_US_POSIX"), value)
    }
}

public struct FailureSummary: Codable, Sendable, Hashable {
    public var source: String
    public var error: String
    public var code: String
    /// The pipeline step that failed.
    public var step: String?

    public init(_ failure: FileFailure) {
        source = failure.source.path
        error = failure.error.description
        code = failure.error.code
        step = failure.step
    }

    /// The error, after the step that failed when there is one.
    public var message: String { step.map { "\($0): \(error)" } ?? error }
}

public struct JobSummary: Codable, Sendable {
    public var operation: String
    public var route: String
    public var results: [ResultSummary]
    public var failures: [FailureSummary]
    public var bytesBefore: Int
    public var bytesAfter: Int
    public var savedBytes: Int
    public var savedPercent: Double

    public init(operation: String, report: JobReport) {
        self.operation = operation
        route = report.route
        results = report.results.map(ResultSummary.init)
        failures = report.failures.map(FailureSummary.init)
        bytesBefore = report.results.reduce(0) { $0 + $1.bytesBefore }
        bytesAfter = report.results.reduce(0) { $0 + $1.bytesAfter }
        savedBytes = bytesBefore - bytesAfter
        savedPercent = bytesBefore > 0 ? (Double(savedBytes) / Double(bytesBefore) * 1000).rounded() / 10 : 0
    }

    /// A few lines for a person or an agent: one per file, then a total when there are several.
    public var text: String {
        var lines = results.map(\.line)
        lines += failures.map { "✗ \(URL(fileURLWithPath: $0.source).lastPathComponent): \($0.message)" }
        if results.count > 1 {
            lines.append("Total \(ByteSize.format(bytesBefore)) → \(ByteSize.format(bytesAfter)) (\(ResultSummary.change(savedBytes, percent: savedPercent))) over \(results.count) files")
        }
        if lines.isEmpty { lines = ["No files to process"] }
        return lines.joined(separator: "\n")
    }
}

extension EsclopError {
    /// A stable machine-readable name for the case.
    public var code: String {
        switch self {
        case .unsupportedFile, .leftAsIs: return "unsupportedFile"
        case .fileNotFound, .backupRemoved: return "fileNotFound"
        case .toolMissing: return "toolMissing"
        case .toolFailed: return "toolFailed"
        case .alreadySmaller, .metadataKept: return "alreadySmaller"
        case .cancelled: return "cancelled"
        case .notPermitted: return "notPermitted"
        case .invalidPipeline: return "invalidPipeline"
        // The fit cases came in later: they keep the codes they had as plain messages.
        case .invalidArgument, .losslessCannotFit: return "invalidArgument"
        case .appNotRunning: return "appNotRunning"
        case .unreadable: return "unreadable"
        case .other, .cannotFit: return "other"
        }
    }
}

// MARK: - Helper processes

public enum HelperProcess {
    public struct Output: Sendable {
        public var status: Int32
        public var stdout: String
        public var stderr: String
        public var timedOut: Bool
    }

    /// Runs a program with no stdin and collects its output, killing it after `timeout`.
    public static func run(_ executable: String, _ arguments: [String], timeout: TimeInterval = 30, environment: [String: String]? = nil) throws -> Output {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        if let environment { process.environment = environment }
        let out = Pipe(), err = Pipe()
        process.standardOutput = out
        process.standardError = err
        process.standardInput = FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        try process.run()

        // Drain both pipes while the child runs: a full pipe would block it forever.
        // Sendable by hand: one reader writes each box; it is read after `group.wait`, which gives
        // up after 5 s (a reader still stuck then can write while it is read).
        final class Box: @unchecked Sendable { var data = Data() }
        let stdoutBox = Box(), stderrBox = Box()
        let group = DispatchGroup()
        for (pipe, box) in [(out, stdoutBox), (err, stderrBox)] {
            group.enter()
            DispatchQueue.global().async {
                box.data = pipe.fileHandleForReading.readDataToEndOfFile()
                group.leave()
            }
        }
        var timedOut = false
        if exited.wait(timeout: .now() + timeout) == .timedOut {
            timedOut = true
            process.terminate()
            if exited.wait(timeout: .now() + 2) == .timedOut { kill(process.processIdentifier, SIGKILL); _ = exited.wait(timeout: .now() + 1) }
        }
        _ = group.wait(timeout: .now() + 5)
        return Output(
            status: process.terminationStatus,
            stdout: String(decoding: stdoutBox.data, as: UTF8.self),
            stderr: String(decoding: stderrBox.data, as: UTF8.self),
            timedOut: timedOut
        )
    }
}
