// SPDX-License-Identifier: GPL-3.0-or-later
//
// Watches the folders `WatchPlan` lists and hands new files to the app model: files of one kind
// that appear in one folder within a second form a burst, a burst larger than the kind's count
// is left alone with a notice (Clop's rule) that can optimise them anyway, and every other file
// goes on as soon as it stops changing: it is optimised or its folder's pipeline runs. Pause
// stops the stream; the settings, the pipelines, the pause and a watched folder that appears,
// moves or goes away all restart it.

import AppKit
import CoreServices
import EsclopCore
import EsclopIPC
import EsclopPipelines
import Foundation
import Observation
import UniformTypeIdentifiers

/// Whether L'Esclop can watch a folder, as the settings and the menu say it.
public enum FolderStatus: Equatable, Sendable {
    case watching
    /// The folder is not there (an unmounted disk, a deleted folder): skipped until it is back.
    case missing
    /// macOS keeps L'Esclop out (Files and Folders privacy): the person has to allow it.
    case unreadable
    /// FSEvents refused the stream, so nothing is watched until the next restart.
    case notWatching

    /// Whether the folder is there, without reading inside it. Reading a protected folder
    /// (Desktop, Documents, Downloads) makes macOS ask for access, so this looks at the folder
    /// itself only. The stream's root watch opens the folder, though, and macOS may ask then:
    /// `FolderWatcher` makes the stream off the main thread for that.
    public static func presence(_ folder: URL) -> FolderStatus {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory), isDirectory.boolValue else { return .missing }
        return .watching
    }

    /// Whether L'Esclop can read the folder: lists it, so macOS may ask for access. For the
    /// Settings row the person is looking at.
    public static func check(_ folder: URL) -> FolderStatus {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory), isDirectory.boolValue else { return .missing }
        do {
            _ = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            return .watching
        } catch {
            return .unreadable
        }
    }
}

@MainActor @Observable
public final class WatchedFolders {
    public private(set) var targets: [WatchTarget] = []
    public private(set) var statuses: [URL: FolderStatus] = [:]
    /// The stream runs (not paused, at least one folder to watch).
    public private(set) var isWatching = false

    @ObservationIgnored let model: AppModel
    @ObservationIgnored let pipelines: () -> [Pipeline]
    @ObservationIgnored private(set) var watcher: FolderWatcher?
    @ObservationIgnored private var bursts: [BurstKey: [URL]] = [:]
    @ObservationIgnored private var burstTasks: [BurstKey: Task<Void, Never>] = [:]
    /// Bursts whose first file, a fresh screenshot, started early. It still counts.
    @ObservationIgnored private var startedEarly = Set<BurstKey>()
    /// When the last file of a burst's folder and kind came.
    @ObservationIgnored private var lastArrival: [BurstKey: ContinuousClock.Instant] = [:]
    /// The files a "too many" notice left alone, by its words: a newer notice with the same words
    /// takes the older one's place while it shows, so its action offers them all.
    @ObservationIgnored private var leftAlone: [String: [URL]] = [:]
    /// Files picked up and not finished yet, held until their job is done: one file runs once,
    /// however many events it brings while it settles and is optimised.
    @ObservationIgnored private(set) var inFlight = Set<String>()
    /// Folders macOS kept L'Esclop out of.
    @ObservationIgnored private(set) var denied = Set<URL>()
    /// How long files of one kind gather into a burst.
    @ObservationIgnored var burstWindow: Duration = .seconds(1)
    /// Where macOS saves screenshots.
    @ObservationIgnored var screenshotFolder: () -> String = OriginSignals.screenshotFolder
    /// Files picked up that arrived whole (`FileSettle.arrivedWhole`), by path, until their job is done.
    @ObservationIgnored private var arrivedWhole = Set<String>()
    /// Waits for a file; the flag says it arrived whole, so the still checks alone settle it.
    @ObservationIgnored var settle: @Sendable (URL, Bool) async -> FileSettle.Outcome = { await FileSettle.wait(for: $0, quiet: $1 ? 0 : FileSettle.quiet) }

    /// Files of one kind that arrive in one folder: a burst in Downloads leaves a Desktop
    /// screenshot alone.
    private struct BurstKey: Hashable {
        let folder: URL
        let kind: MediaKind
    }

    /// The batch a burst's files share, opened by its first file that is optimised: a burst
    /// that goes to a pipeline or is skipped opens no window.
    private final class BurstBatch {
        var batch: Batch?
    }

    public init(model: AppModel, pipelines: @escaping () -> [Pipeline]) {
        self.model = model
        self.pipelines = pipelines
    }

    /// Folders being watched now: existing and readable.
    public var watchedCount: Int { isWatching ? statuses.values.filter { $0 == .watching }.count : 0 }

    /// Reads the settings and the pipelines again and restarts the stream. A folder macOS kept
    /// L'Esclop out of stays out (no reads, no new question) until `retryDenied`: the folder
    /// lists changed, or the app starts again.
    public func refresh(retryDenied: Bool = false) {
        refresh(retryDenied: retryDenied, since: nil)
    }

    private func refresh(retryDenied: Bool, since: FSEventStreamEventId?) {
        if retryDenied { denied.removeAll() }
        targets = WatchPlan.targets(settings: model.settings, pipelines: pipelines())
        statuses = Dictionary(targets.map { target in
            (target.folder, denied.contains(target.folder) ? .unreadable : FolderStatus.presence(target.folder))
        }, uniquingKeysWith: { first, _ in first })
        // Missing folders too: the stream reports them when they appear.
        // ponytail: one missing path FSEvents refuses (over 1 KB long) stops the whole stream and
        // every row says not watching; retry with the existing folders only if that is ever seen.
        let folders = targets.map(\.folder).filter { statuses[$0] != .unreadable }
        watcher?.stop()
        defer { model.watchedFolderCount = watchedCount }
        guard !model.paused, !folders.isEmpty else {
            isWatching = false
            return
        }
        let watcher = watcher ?? FolderWatcher(rootChanged: { [weak self] in
            Task { @MainActor in self?.refresh() }
        }) { [weak self] files, renamed in
            Task { @MainActor in self?.received(files, renamed: renamed) }
        }
        self.watcher = watcher
        // Watching until FSEvents says otherwise: the stream is made off the main thread, as
        // macOS may first ask the person for access (`FolderWatcher.maker`).
        isWatching = true
        watcher.start(folders, since: since) { [weak self, weak watcher] started in
            guard let self else { return }
            if started {
                // A folder that moved or appeared while the stream was being made: FSEvents may
                // hold the other state, and then never reports the way back. Make the stream
                // again, from the same event id so that no file in between is missed.
                if let watcher, folders.contains(where: { self.statuses[$0] != FolderStatus.presence($0) }) {
                    return refresh(retryDenied: false, since: watcher.since)
                }
            } else {
                isWatching = false
                for (folder, status) in statuses where status == .watching { statuses[folder] = .notWatching }
            }
            model.watchedFolderCount = watchedCount
        }
    }

    public func stop() {
        watcher?.stop()
        isWatching = false
        model.watchedFolderCount = 0
    }

    /// The settings that change what is watched.
    public static let settingKeys: [String] = WatchPlan.lists.flatMap { [$0.1.key, $0.2.key] }
        + [EsclopSettings.pauseAutomaticOptimisations.key, EsclopSettings.watchedFolderRules.key]

    // MARK: Events

    /// Files the stream reported. Decided at once (a stat and an xattr read each), so files that
    /// arrive together join the same burst.
    func received(_ files: [URL], renamed: Set<URL> = []) {
        guard isWatching, !model.paused else { return }
        let firstSeen = Date()
        let screenshots = WatchPlan.canonical(screenshotFolder()).path
        // One spelling per file (/var or /private/var), whoever reports it.
        // A file that changes while its job runs is looked at again by `process`.
        for reported in files {
            let file = reported.resolvingSymlinksInPath()
            guard !inFlight.contains(file.path) else { continue }
            let folder = WatchPlan.canonical(file.deletingLastPathComponent().path)
            guard !denied.contains(folder) else { continue }
            let size: Int
            let modified: Date?
            do {
                let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
                size = (attributes[.size] as? NSNumber)?.intValue ?? 0
                modified = attributes[.modificationDate] as? Date
            } catch {
                if Self.isDenied(error) { deny(folder) }
                continue
            }
            let decision = WatchPlan.decide(
                file, targets: targets, size: size, isMarked: OptimisedMark.isMarked(file), restored: RestoredMark.holds(file),
                justWritten: model.wasJustWritten(file), ignored: Self.isIgnored(file), isSourceText: MediaKind.isSourceText(file),
                limits: { self.model.factory.sizeLimits(for: $0) }
            )
            guard let kind = decision.kind else { continue }
            inFlight.insert(file.path)
            let renamed = renamed.contains(reported)
            let isScreenshot = Self.isScreenshot(file, kind: kind, folder: folder.path, screenshots: screenshots)
            if FileSettle.arrivedWhole(renamed: renamed, isScreenshot: isScreenshot, modified: modified, firstSeen: firstSeen) {
                arrivedWhole.insert(file.path)
            }
            let key = BurstKey(folder: folder, kind: kind)
            let now = ContinuousClock.now
            let isFirst = bursts[key] == nil && lastArrival[key].map { now - $0 >= burstWindow } ?? true
            lastArrival[key] = now
            add(file, to: key)
            if isFirst, FileSettle.isFreshScreenshot(renamed: renamed, isScreenshot: isScreenshot, modified: modified, firstSeen: firstSeen) {
                Task { [weak self] in await self?.startEarly(file, in: key) }
            }
        }
    }

    /// macOS refused to let L'Esclop read in `folder`: it leaves the stream and its Settings row
    /// says why. Nothing else happens: no notice, no new attempt.
    func deny(_ folder: URL) {
        guard !denied.contains(folder) else { return }
        denied.insert(folder)
        refresh()
    }

    nonisolated static func isDenied(_ error: Error) -> Bool {
        let error = error as NSError
        if error.domain == NSCocoaErrorDomain, error.code == NSFileReadNoPermissionError { return true }
        if error.domain == NSPOSIXErrorDomain, [Int(EPERM), Int(EACCES)].contains(error.code) { return true }
        if let underlying = error.userInfo[NSUnderlyingErrorKey] as? Error { return isDenied(underlying) }
        return false
    }

    private func add(_ file: URL, to key: BurstKey) {
        bursts[key, default: []].append(file)
        guard burstTasks[key] == nil else { return }
        burstTasks[key] = Task { [weak self] in
            guard let self else { return }
            try? await Task.sleep(for: burstWindow)
            close(key)
        }
    }

    /// A fresh screenshot that came alone, a burst window or more after the file before it, does
    /// not wait for its burst to close. It stays in the burst's count. Without every proof it
    /// stays in the burst too, and takes the ordinary way. While L'Esclop works on any file it
    /// takes that way as well: the new file may be a step's own (`rename`), not yet noted.
    private func startEarly(_ file: URL, in key: BurstKey) async {
        guard await FileSettle.isWholeScreenshot(file), model.activeFiles == 0, bursts[key] == [file] else { return }
        bursts[key] = []
        startedEarly.insert(key)
        await process(file, batch: nil, settled: true)
        // FSEvents repeats "renamed" with a later change of attributes, and a file left unchanged
        // has no mark: it is held past those, as the ordinary wait did, so it does not run again.
        inFlight.insert(file.path)
        let done = FileSettle.snapshot(file)
        try? await Task.sleep(for: .seconds(AppModel.writeProtection))
        inFlight.remove(file.path)
        // Another file took its name meanwhile, and its events were passed over.
        if FileSettle.snapshot(file) != done { received([file]) }
    }

    /// The burst is complete: too many files are left alone, with a notice that can optimise
    /// them anyway; the rest go on.
    private func close(_ key: BurstKey) {
        let burst = Burst(
            kind: key.kind, files: bursts[key] ?? [], limit: WatchPlan.countLimit(key.kind, settings: model.settings),
            started: startedEarly.remove(key) == nil ? 0 : 1
        )
        bursts[key] = nil
        burstTasks[key] = nil
        guard burst.isTooLarge else { return start(burst.files) }
        burst.files.forEach { inFlight.remove($0.path); arrivedWhole.remove($0.path) }
        let title = Self.tooManyTitle(key.kind, count: burst.limit)
        let folder = PathInput.abbreviate(key.folder)
        let detail = Self.tooManyDetail(folder, started: burst.started > 0)
        // A notice that went, unanswered or closed, took its files with it. The match is the one
        // `AppModel.notice` replaces by (same action and words): change them together.
        let shown = model.cards.contains { card in
            guard case let .notice(shownTitle, shownDetail) = card.phase else { return false }
            return card.noticeAction?.action == .optimiseAnyway && shownTitle == title && shownDetail == detail
        }
        let words = title + detail
        leftAlone[words] = (shown ? leftAlone[words] ?? [] : []) + burst.files
        model.notice(
            title, detail,
            action: (.optimiseAnyway, { [weak self] in self?.optimiseAnyway(self?.leftAlone.removeValue(forKey: words) ?? []) })
        )
    }

    /// The notice's action: the files it left alone, unless they are already on their way.
    func optimiseAnyway(_ files: [URL]) {
        start(files.filter { inFlight.insert($0.path).inserted })
    }

    /// Each file waits for itself alone: one still being written holds no other. A burst the
    /// size of a batch shares one batch window, as dropped files do; rows join as files start.
    private func start(_ files: [URL]) {
        let batch = files.count >= model.batchThreshold ? BurstBatch() : nil
        for file in files {
            Task { [weak self] in await self?.process(file, batch: batch) }
        }
    }

    /// Settles one file, decides it again (it may have been optimised or replaced meanwhile) and
    /// runs its job; the file stays in flight until the job is done. A file that changed while its
    /// job ran is still the new version, and gets one more pass: it settles as a file that may be
    /// growing, and then runs. After that only a new event brings it back. `settled`: it was
    /// waited for.
    private func process(_ file: URL, batch: BurstBatch?, settled: Bool = false) async {
        defer { inFlight.remove(file.path); arrivedWhole.remove(file.path) }
        let outcome = settled ? .steady : await settle(file, arrivedWhole.contains(file.path))
        guard await run(file, settled: outcome, batch: batch) else { return }
        // Not what L'Esclop wrote any more, if an earlier step of a workflow did.
        model.forgetWritten(file)
        _ = await run(file, settled: await settle(file, false), batch: batch)
    }

    /// True when the file changed while its job ran.
    private func run(_ file: URL, settled: FileSettle.Outcome, batch: BurstBatch?) async -> Bool {
        guard !model.paused else { return false }
        if settled == .unreadable {
            model.notice(
                Strings.format("Could not read %@", file.lastPathComponent),
                Strings.text("L’Esclop is not allowed to open it, so it left it alone.")
            )
            return false
        }
        guard settled == .steady else { return false }
        var decision = WatchPlan.decide(
            file, targets: targets, size: Self.size(of: file), isMarked: OptimisedMark.isMarked(file), restored: RestoredMark.holds(file),
            justWritten: model.wasJustWritten(file), ignored: Self.isIgnored(file), isSourceText: MediaKind.isSourceText(file),
            limits: { self.model.factory.sizeLimits(for: $0) }
        )
        // Pixels are read once the file is whole, and only for a folder with pixel limits.
        if let kind = decision.kind, kind == .image || kind == .video,
           let rules = targets.first(where: { $0.folder.path == file.deletingLastPathComponent().path })?.rules,
           rules.minPixels != nil || rules.maxPixels != nil,
           let skip = rules.skip(longerSide: await SystemMediaInspector().pixelSize(file).map { max($0.width, $0.height) }) {
            decision = .skip(skip)
        }
        // The burst's batch, opened by its first file to start.
        func shared() -> Batch? {
            if let batch, batch.batch == nil { batch.batch = model.openBatch(origin: .watchedFolder) }
            return batch?.batch
        }
        let before = FileVersion(file)
        let report: JobReport
        switch decision {
        case .optimise:
            let job = model.factory.job(for: file, origin: .watchedFolder)
            report = await model.run(job, batch: job.request.showResultUI ? shared() : nil, watched: true)
        case let .pipeline(name, _): report = await model.runPipeline(name, onWatched: file, batch: shared)
        case .skip: return false
        }
        // Only when the job left nothing: a workflow that had already made or moved a file would do
        // it again, over what is there now.
        return report.results.isEmpty && report.failures.contains { $0.error == .changedMeanwhile } && FileVersion(file) != before
    }

    /// `started`: the first was a fresh screenshot, already on its way when the others came.
    static func tooManyDetail(_ folder: String, started: Bool) -> String {
        started
            ? Strings.format("They appeared together in %@. L’Esclop had already started on the first and left the others alone.", folder)
            : Strings.format("They appeared together in %@, so L’Esclop left them alone.", folder)
    }

    static func tooManyTitle(_ kind: MediaKind, count: Int) -> String {
        switch kind {
        case .image: return Strings.format("More than %d new images at once", count)
        case .video: return count == 1 ? Strings.text("More than one new video at once") : Strings.format("More than %d new videos at once", count)
        case .pdf: return Strings.format("More than %d new PDFs at once", count)
        case .audio: return Strings.format("More than %d new audio files at once", count)
        }
    }

    /// An image in the folder macOS saves screenshots to, under a name it gives them: the sure,
    /// cheap case of a file that arrives whole.
    nonisolated static func isScreenshot(_ file: URL, kind: MediaKind, folder: String, screenshots: String) -> Bool {
        guard kind == .image, folder == screenshots else { return false }
        var signals = OriginSignals(inputType: UTType(filenameExtension: file.pathExtension)?.identifier ?? "public.image")
        signals.fileName = file.lastPathComponent
        signals.folder = folder
        signals.screenshotFolder = screenshots
        return OriginClassifier.classify(signals) == .screenshot
    }

    /// The folder's `.esclopignore` or `.clopignore`, or the one for the file's kind
    /// (`.clopignore-video`), matches the file's name.
    // ponytail: the ignore files (up to four) are read on the main actor for each new file
    // (twice: on arrival and before its job), a few small reads; read them once per burst if a
    // large unzip into a watched folder shows as a hang.
    nonisolated static func isIgnored(_ file: URL) -> Bool {
        IgnoreFile.ignores(file.lastPathComponent, patterns: IgnoreFile.patterns(in: file.deletingLastPathComponent(), for: MediaKind.of(file)))
    }

    nonisolated static func size(of url: URL) -> Int {
        ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.intValue ?? 0
    }
}
