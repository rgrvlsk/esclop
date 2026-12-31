// SPDX-License-Identifier: GPL-3.0-or-later
//
// Where work comes from inside the app: the clipboard watcher, the drop zone and the hotkeys. A
// saved pipeline with the `clipboard` or `dropZone` trigger runs instead of the plain optimisation
// for the kinds of file it has steps for.

import AppKit
import EsclopCore
import EsclopIPC
import EsclopMCP
import EsclopOptimisers
import EsclopPipelines
import Foundation
import UniformTypeIdentifiers

extension AppModel {
    // MARK: Clipboard

    /// What the clipboard watcher decided, with the copy it decided on.
    public func handleClipboard(_ action: ClipboardAction) {
        switch action.withVersions() {
        case .ignore:
            return
        case let .optimiseImage(data, type, copy):
            // Read now: someone may save another workflow while the clipboard is looked at.
            let triggered = pipelines(for: .clipboard)
            Task {
                // Our own write, back again without its marker: a result already, not a new copy.
                guard await !clipboard.run({ $0.isOwnBytes(.image(data, type)) }) else { return }
                optimiseImageData(data, type: type, aggressive: false, copy: copy, pipeline: { Self.first(of: triggered, for: $0) })
            }
        case let .optimiseFiles(urls, copied, copy):
            let triggered = pipelines(for: .clipboard)
            Task {
                guard await !clipboard.run({ $0.isOwnBytes(.files(urls)) }) else { return }
                optimise(urls, origin: .clipboard, copy: copy, copied: copied, pipeline: { Self.first(of: triggered, for: $0) })
            }
        case let .optimiseAddress(address, copy):
            let triggered = pipelines(for: .clipboard)
            Task { await optimiseAddress(address, as: .automatic, copy: copy, pipeline: { Self.first(of: triggered, for: $0) }) }
        case let .offerAddress(address, copy):
            offer(address, copy: copy)
        }
    }

    /// How a copied web address came to be downloaded.
    enum AddressRequest {
        /// The hotkey: whatever the clipboard settings say, up to `WebDownload.largest`.
        case asked
        /// A click on the offer: an automatic download (`WebDownload.Terms.automatic`) within the
        /// kind's automatic size limit, whose refusal is a notice.
        case offered
        /// On its own ("Download and optimise"): as offered, a copied file's rules apply to what
        /// arrives, and a refusal is silent: nobody asked, and the watcher sees each copy once.
        case automatic
    }

    /// A copied web address of media, offered on a brief card with its name and host. Nothing is
    /// fetched before the click, which downloads and optimises it as the hotkey does. Each
    /// address is offered once a session; a newer offer takes an older one's place.
    func offer(_ address: URL, copy: ClipboardCopy) {
        guard offeredAddresses.insert(address).inserted else { return }
        cards.filter { $0.noticeAction?.action == .download }.forEach(dismiss)
        notice(address.lastPathComponent, address.host() ?? "", action: (.download, { [weak self] in
            guard let self else { return }
            let triggered = pipelines(for: .clipboard)
            Task { await self.optimiseAddress(address, as: .offered, copy: copy, pipeline: { Self.first(of: triggered, for: $0) }) }
        }), hideAfter: 4)
    }

    /// A copied web address of media: downloaded (`WebDownload.fetch`, with its limits) under a
    /// working card that Stop cancels, then optimised as a copied file, so its result goes back
    /// on the clipboard while the clipboard still holds the address. A refusal on the hotkey or
    /// the offer is a notice, as a refused drop is; see `AddressRequest`.
    func optimiseAddress(_ address: URL, as request: AddressRequest, aggressive: Bool = false, copy: ClipboardCopy, pipeline: @escaping (URL) -> Pipeline?) async {
        let largest = request == .asked ? WebDownload.largest : MediaKind.of(address).map { factory.sizeLimits(for: $0).max } ?? WebDownload.largest
        let card = downloadCard(named: Self.downloadName(address), origin: .clipboard)
        let terms = WebDownload.Terms(largest: largest, automatic: request != .asked, progress: card.downloadProgress)
        let download = download
        let transfer = Task { try await download(address, terms) }
        card.cancelWork = { transfer.cancel() }
        let file: URL
        do {
            file = try await transfer.value
        } catch {
            downloaded(card)
            guard request != .automatic, !transfer.isCancelled else { return }
            notice(Strings.text("Could not download the copied address"), CardPresentation.message(for: error))
            return
        }
        // Stopped just as the file arrived: it goes too.
        guard downloaded(card) else { return Self.discardDownload(file) }
        if request == .automatic, factory.automaticSkip(for: file) != nil { return Self.discardDownload(file) }
        if WebDownload.isInsecure(address) {
            notice(Strings.format("%@ came over insecure http", file.lastPathComponent), Strings.text("It may have been changed on the way."))
        }
        optimise([file], origin: .clipboard, aggressive: aggressive, copy: copy, pipeline: pipeline)
    }

    /// What a download's card calls it: the address's last part, or its host when the address
    /// has no path ("example.com/").
    nonisolated static func downloadName(_ address: URL) -> String {
        let last = address.lastPathComponent
        return last.isEmpty || last == "/" ? address.host() ?? address.absoluteString : last
    }

    /// A working card for a download (a copied address, a drop's promised or web files), shown
    /// from its start; Stop runs `cancelWork`, which stops the transfer.
    // ponytail: the card gives its place to the file's own card when the file arrives, instead
    // of becoming it (a card's source is fixed). Morph them if the swap shows.
    func downloadCard(named name: String, origin: RequestOrigin) -> ResultCard {
        let card = ResultCard(jobID: UUID(), source: URL(fileURLWithPath: "/").appendingPathComponent(name), origin: origin, bytesBefore: 0, phase: .working(fraction: -1))
        card.displayName = name
        card.downloading = true
        add(card)
        return card
    }

    /// The download behind `card` ended: its card goes. False when Stop had already taken it.
    @discardableResult
    func downloaded(_ card: ResultCard) -> Bool {
        guard cards.contains(where: { $0.id == card.id }) else { return false }
        card.cancelWork = nil
        dismiss(card)
        return true
    }

    /// A download or promised file that is not optimised after all goes at once: a download with
    /// its own folder. Only inside L'Esclop's temporary folder; anything else stays.
    nonisolated static func discardDownload(_ file: URL) {
        // Resolved on both sides: a promise may name /private/var for /var.
        let folder = file.deletingLastPathComponent().resolvingSymlinksInPath()
        if folder.deletingLastPathComponent().path == WebDownload.folder.resolvingSymlinksInPath().path {
            try? FileManager.default.removeItem(at: folder)
        } else if folder.path.hasPrefix(Paths.temporary.resolvingSymlinksInPath().path + "/") {
            try? FileManager.default.removeItem(at: file)
        }
    }

    /// Origin, format and rule for a copied file, read before it is optimised (stripping
    /// metadata removes the screenshot mark). A rule replaces the default choice.
    /// A pipeline that runs instead takes the rule's place.
    func clipboardContext(for file: URL, copy: ClipboardCopy, aggressive: Bool, pipeline: Pipeline? = nil) async -> CardContext {
        let signals = await OriginSignals.read(file, sourceApp: copy.app, pasteboardTypes: copy.types)
        let origin = OriginClassifier.classify(signals)
        if !aggressive, pipeline == nil, let rule = rules.rule(origin: origin, inputType: signals.inputType) {
            return CardContext(origin: origin, inputType: signals.inputType, choice: rule.choice, rule: rule)
        }
        return CardContext(origin: origin, inputType: signals.inputType, choice: OptimiseChoice(compression: aggressive ? .aggressive : .adaptive))
    }

    /// Optimises files; results go back on the clipboard when they came from it and the setting
    /// says so.
    public func optimise(_ urls: [URL], origin: RequestOrigin, aggressive: Bool = false) {
        optimise(urls, origin: origin, aggressive: aggressive, versions: PathInput.versions(of: urls))
    }

    /// `versions`: the files as they were when someone chose them, before any question.
    func optimise(_ urls: [URL], origin: RequestOrigin, aggressive: Bool = false, versions: [String: FileVersion]) {
        if urls.count > 1, origin == .app || origin == .finder || origin == .dropZone {
            guard let choice = chooseBatch(urls, aggressive) else { return }
            optimise(urls, origin: origin, aggressive: aggressive, copy: nil, versions: versions, adjust: { choice.apply(to: &$0.request) })
        } else {
            optimise(urls, origin: origin, aggressive: aggressive, copy: nil, versions: versions)
        }
    }

    /// `copied` is everything the copy put on the clipboard, in order (`urls` when nil). When the
    /// last file is done, the results go back in the places of their originals, once. `pipeline`
    /// is the pipeline that runs on a file instead of the plain optimisation, if any; `adjust` changes
    /// each job (Finder's Convert to WebP). `known`: by the path in `urls`, what the file each job
    /// works on is known as (`OptimisationRequest.knownVersion`).
    func optimise(
        _ urls: [URL], origin: RequestOrigin, aggressive: Bool = false, copy: ClipboardCopy?, copied: [URL]? = nil,
        originals: [URL: URL] = [:], versions: [String: FileVersion]? = nil, known: [String: FileVersion] = [:], held: [String: HeldPipeline] = [:], adjust: @escaping (inout OptimisationJob) -> Void = { _ in }, pipeline: (URL) -> Pipeline? = { _ in nil }
    ) {
        let copyBack = origin == .clipboard && EsclopSettings.autoCopyToClipboard.value(in: settings)
        if copyBack, let copy { holdOnClipboard(copied ?? urls, at: copy.changeCount) }
        // Results of dropped files go on the clipboard, once all are done, when the person asked.
        let copyDropped = origin == .dropZone && EsclopSettings.copyDroppedResults.value(in: settings)
        let putBack = PutBack()
        // What goes away is each file as it was dropped or copied, not one put in its place since.
        let versions = versions ?? copy?.versions ?? [:]
        func asked(_ file: URL) -> FileVersion { versions[file.path] ?? .asked(file) }
        // The pipelines chosen, by name: someone may save another under a name before a job starts.
        var held = held
        let jobs = zip(urls, urls.map(pipeline)).map { url, triggered -> (url: URL, triggered: Pipeline?, job: OptimisationJob) in
            let source = originals[url] ?? url
            var job = factory.job(for: source, origin: origin, aggressive: aggressive)
            job.request.knownVersion = known[url.path]
            // Whether they bind the job is known as it starts (`process`).
            job.request.askedVersions = [source.path: asked(source)]
            guard let triggered else { return (url, nil, job) }
            var piped = job
            Self.use(triggered, in: &piped)
            if held[triggered.name] == nil { held[triggered.name] = HeldPipeline(triggered) }
            let sends = sendsFiles(piped, held: held[triggered.name])
            if origin == .clipboard {
                // Copying is not a request to change the original: the pipeline runs on a copy, which
                // goes back on the clipboard. Without one, the plain optimisation (a copy too) runs.
                // The copy is of the file as it is known, or in doubt from the start.
                let isKnown = known[url.path].map { FileVersion(url) == $0 }
                piped.request.knownVersion = isKnown.map { _ in .never }
                if isKnown == false { piped.request.staysHere = true }
                do {
                    let copy: MadeFile
                    do {
                        copy = try Self.workingCopy(of: url, asked: asked(url))
                        // From here on it is this copy that is known, also for Try Again.
                        if isKnown == true { piped.request.knownVersion = copy.version ?? .never }
                    } catch where !sends {
                        // Not what was copied: worked on all the same, and it stays here.
                        copy = try Self.workingCopy(of: url)
                        piped.request.staysHere = true
                    }
                    piped.request.sources = [copy.url]
                    piped.request.askedVersions = [copy.url.path: copy.version ?? .never]
                } catch {
                    guard sends, FileVersion(url) != asked(url) else { return (url, nil, job) }
                    // Not what was copied: the job fails and says so. It is for a copy that is not
                    // there, never for the file itself: Try Again must not run on that one.
                    let missing = OutputLocation.temporary.destination(for: url, extension: url.pathExtension)
                    piped.request.sources = [missing]
                    piped.request.askedVersions = [missing.path: .never]
                }
            }
            return (url, triggered, piped)
        }
        // A pipeline that hides its result keeps its files out of the batch window too.
        let shown = jobs.filter(\.job.request.showResultUI)
        // Too many for floating results: one batch window for all of them.
        let batch = shown.count >= batchThreshold ? openBatch(origin: origin) : nil
        // Every file shows in the window at once, waiting, before its job starts.
        for item in shown {
            let source = item.job.request.sources[0]
            batch?.add(source, bytes: Self.size(of: source))
        }
        var runs: [Task<Void, Never>] = []
        let heldNow = held
        for (item, triggered, base) in jobs {
            // Replace the item that was copied, even when two outputs share an original.
            let onResult: ((OptimisationResult) -> Void)? = copyBack || copyDropped ? { result in
                let replacement = (item, result.output)
                putBack.results.append(replacement)
                guard putBack.done else { return }
                // ponytail: a dropped file retried after the rest replaces the clipboard with its own
                // result alone; gather them as `appendClipboardResults` does if someone minds.
                if copyBack {
                    Task { await self.putBackOnClipboard([replacement], since: copy?.changeCount) }
                } else { self.writeClipboard(files: [result.output]) }
            } : nil
            let url = originals[item] ?? item
            runs.append(Task {
                var job = base
                adjust(&job)
                var context: CardContext?
                if origin == .clipboard {
                    context = await clipboardContext(for: url, copy: copy ?? ClipboardCopy(changeCount: 0), aggressive: aggressive, pipeline: triggered)
                    if let context, context.rule != nil { context.choice.apply(to: &job.request) }
                }
                let pixels = originals[item] != nil && Self.isCopiedImage(url)
                if pixels { job.request.location = .inPlace }
                let report = await run(job, displayName: pixels ? Strings.text("Copied image") : nil, context: context,
                                       batch: job.request.showResultUI ? batch : nil, copy: copy, held: Self.name(of: job).flatMap { heldNow[$0] }, onResult: onResult)
                // A dropped file already optimised goes on the clipboard as it is, so a paste
                // gives everything dropped.
                if copyDropped, report.failures.first?.error.isUnchanged == true {
                    putBack.results.append((url, url))
                }
            })
        }
        guard copyBack || copyDropped else { return }
        Task {
            for run in runs { await run.value }
            putBack.done = true
            if copyBack {
                await putBackOnClipboard(putBack.results, since: copy?.changeCount)
            } else if !putBack.results.isEmpty {
                writeClipboard(files: putBack.results.map(\.new))
            }
        }
    }

    /// The pipeline a job runs, by name.
    nonisolated static func name(of job: OptimisationJob) -> String? {
        if case let .pipeline(name) = job.operation { name } else { nil }
    }

    /// One folder per copy so the temporary sweep expires them independently. A copied
    /// image keeps its display name and in-place behaviour on subsequent runs.
    // ponytail: the pipeline caller copies on the main actor. Move that copy off the
    // main actor if a large file from another volume shows as a hang.
    /// `asked`: the only version of `file` to copy.
    nonisolated static func workingCopy(of file: URL, copiedImage: Bool = false, asked: FileVersion? = nil) throws -> MadeFile {
        let copy = copiedImage
            ? Clipboard.folder.appendingPathComponent(UUID().uuidString, isDirectory: true).appendingPathComponent(file.lastPathComponent)
            : OutputLocation.temporary.destination(for: file, extension: file.pathExtension)
        try FileManager.default.createDirectory(at: copy.deletingLastPathComponent(), withIntermediateDirectories: true)
        return try MadeFile.copy(of: file, to: copy, asked: asked)
    }

    /// The results of one copy, gathered until its last file is done (a retry's result arrives
    /// only through `onResult`, not in the first run's report).
    @MainActor private final class PutBack {
        var results: [(old: URL, new: URL)] = []
        var done = false
    }

    /// Copied pixels: saved to a temporary file, optimised in place (the backup is the original),
    /// then put back on the clipboard. `own`: L'Esclop wrote them there, and pixels do not say which
    /// file they came from, so what is made of them stays here.
    func optimiseImageData(_ data: Data, type: UTType, aggressive: Bool, copy: ClipboardCopy, own: Bool = false, pipeline: (URL) -> Pipeline? = { _ in nil }) {
        let file: URL
        do {
            guard let url = try Clipboard.materialise(.image(data, type)).first else { return }
            file = url
        } catch {
            notice(Strings.text("Could not read the copied image"), CardPresentation.message(for: error))
            return
        }
        let copyBack = EsclopSettings.autoCopyToClipboard.value(in: settings)
        // The file stands for the copied pixels on the clipboard.
        if copyBack { holdOnClipboard([file], at: copy.changeCount) }
        var base = factory.job(for: file, origin: .clipboard, aggressive: aggressive, location: .inPlace)
        if own { base.request.staysHere = true }
        base.request.askedVersions = [file.path: .asked(file)]
        let triggered = pipeline(file)
        if let triggered { Self.use(triggered, in: &base) }
        Task {
            var job = base
            let context = await clipboardContext(for: file, copy: copy, aggressive: aggressive, pipeline: triggered)
            if context.rule != nil { context.choice.apply(to: &job.request) }
            await run(job, displayName: Strings.text("Copied image"), context: context, copy: copy, held: triggered.map { HeldPipeline($0) }, onResult: { result in
                guard copyBack else { return }
                Task { await self.putBackOnClipboard([(result.source, result.output)], since: copy.changeCount) }
            })
        }
    }

    /// The hotkey and menu command: whatever is on the clipboard now, whatever the automatic
    /// rules say. Harder re-runs each optimised item from its original.
    public func optimiseClipboardNow(aggressive: Bool) {
        Task { await optimiseClipboard(aggressive: aggressive) }
    }

    /// A pipeline's own hotkey: the pipeline runs on whatever is on the clipboard now, also on a
    /// result L'Esclop put there.
    public func runOnClipboard(_ pipeline: Pipeline) {
        Task { await optimiseClipboard(aggressive: false, pipeline: pipeline) }
    }

    func optimiseClipboard(aggressive: Bool, pipeline: Pipeline? = nil) async {
        let (now, versions) = await clipboard.run { keeper in
            var now = keeper.snapshot()
            // A copied link is its file, as a link given to the CLI is; results go back in its place.
            if case let .files(urls) = now.content { now.content = .files(urls.map(PathInput.resolvingLink)) }
            let files: [URL] = switch now.content {
            case let .files(urls): urls
            case let .path(url): [url]
            default: []
            }
            return (now, PathInput.versions(of: files))
        }
        let content = now.content
        // The clipboard already holds one of L'Esclop's results: show that result again instead
        // of optimising it a second time (which made a twin card with no saving).
        if pipeline == nil, !aggressive, now.own {
            ownResult(on: content)
            return
        }
        // The app it came from, for a pipeline's `if(copiedBy:)`, when the watcher saw the copy.
        var copy = ClipboardCopy(changeCount: now.count, app: now.app)
        copy.versions = versions
        switch content {
        case let .files(files):
            let media = files.filter { MediaKind.of($0) != nil }
            guard !media.isEmpty else { return notice(Strings.text("Nothing to optimise"), Strings.text("The copied files are not images, videos, PDFs or audio.")) }
            if pipeline == nil, aggressive, now.marked {
                await optimiseAgain(media, copied: files, copy: copy, written: now.written)
            } else {
                var known: [String: FileVersion] = [:]
                if now.marked {
                    let results = await ownResults(for: media, versions: versions).results
                    for file in media {
                        let there = versions[file.path] ?? .asked(file)
                        known[file.path] = Self.isKnown(results[file], there: there, written: now.written[file.path]) ? there : .never
                    }
                }
                optimise(media, origin: .clipboard, aggressive: aggressive, copy: copy, copied: files, known: known, pipeline: { _ in pipeline })
            }
        case let .path(url):
            // A path L'Esclop wrote there says nothing about which file it was.
            optimise([url], origin: .clipboard, aggressive: aggressive, copy: copy, known: now.marked ? [url.path: .never] : [:], pipeline: { _ in pipeline })
        case let .image(data, type), let .base64Image(data, type):
            optimiseImageData(data, type: type, aggressive: aggressive, copy: copy, own: now.own, pipeline: { _ in pipeline })
        case let .address(address):
            // Asked for: downloaded whatever `optimiseURLClipboard` and the kinds' switches say.
            await optimiseAddress(address, as: .asked, aggressive: aggressive, copy: copy, pipeline: { _ in pipeline })
        case .empty:
            notice(Strings.text("Nothing to optimise"), Strings.text("Copy an image or a file first."))
        }
    }

    /// The clipboard holds a result L'Esclop wrote: refresh its card, or bring it back from
    /// Recent Results.
    private func ownResult(on content: ClipboardContent) {
        // L'Esclop's own link or text: nothing to optimise, and the hotkey says so.
        guard case let .files(urls) = content else {
            notice(Strings.text("Nothing to optimise"), Strings.text("Copy an image or a file first."))
            return
        }
        let paths = Set(urls.map { $0.standardizedFileURL.resolvingSymlinksInPath().path })
        func holds(_ url: URL) -> Bool { paths.contains(url.standardizedFileURL.resolvingSymlinksInPath().path) }
        if let card = cards.first(where: { holds($0.shownFile) }) {
            settle(card)
        } else if let result = recent.first(where: { holds($0.output) }) {
            show(result)
        }
    }

    /// Harder starts from the original without undoing a conversion on disk. A later
    /// copy of the same output must still point to a usable file.
    private func optimiseAgain(_ media: [URL], copied: [URL], copy: ClipboardCopy, written: [String: FileVersion]) async {
        var copy = copy
        // The originals as they are now, before the log is read and the others are copied.
        let (results, named) = await ownResults(for: media, versions: copy.versions) { found in
            copy.versions.merge(PathInput.versions(of: found.map(\.source))) { first, _ in first }
        }
        func startsElsewhere(_ file: URL) -> Bool { results[file].map { $0.backup != nil || $0.output != $0.source } ?? named.contains(file) }
        // Beside results, a file L'Esclop left as it was stays so; alone, it is what was asked for.
        let media = media.contains(where: startsElsewhere) ? media.filter(startsElsewhere) : media
        let backups = BackupStore(root: service.context.locations.backups)
        var items: [URL] = []
        var originals: [URL: URL] = [:]
        // Harder works on whatever is there; what it makes is uploaded on its own only when that is
        // still what the clipboard and the result stand for.
        var known: [String: FileVersion] = [:]
        for file in media where known[file.path] == nil {
            let there = copy.versions[file.path] ?? .asked(file), result = results[file]
            let isKnown = Self.isKnown(result, there: there, written: written[file.path])
            guard let result, result.backup != nil || result.output != result.source else {
                known[file.path] = isKnown ? there : .never
                items.append(file)
                continue
            }
            do {
                let pixels = Self.isCopiedImage(result.source)
                if result.backup != nil || pixels {
                    // A job and its card may later change their input. Never hand them the managed backup.
                    let from = result.backup == nil ? copy.versions[result.source.path] ?? .asked(result.source) : nil
                    let (made, isOriginal) = try await Task.detached { () -> (MadeFile, Bool) in
                        guard result.backup != nil else {
                            return (try Self.workingCopy(of: result.source, copiedImage: pixels, asked: from), from == result.madeFrom)
                        }
                        let input = try backups.validatedBackup(for: result)
                        if let made = try? Self.workingCopy(of: input, copiedImage: pixels, asked: backups.kept(at: input)) { return (made, true) }
                        // Another file in the backup's place, or one from before 0.2.4.
                        return (try Self.workingCopy(of: input, copiedImage: pixels), false)
                    }.value
                    originals[file] = made.url
                    copy.versions[made.url.path] = made.version ?? .never
                    known[file.path] = isKnown && isOriginal ? made.version ?? .never : .never
                } else {
                    originals[file] = result.source
                    known[file.path] = isKnown ? result.madeFrom ?? .never : .never
                }
            } catch {
                known[file.path] = .never
                notice(Strings.format("Could not optimise %@", result.source.lastPathComponent), CardPresentation.message(for: error))
                continue
            }
            if let card = cards.first(where: { $0.result?.id == result.id }) { dismiss(card) }
            items.append(file)
        }
        guard !items.isEmpty else { return }
        optimise(items, origin: .clipboard, aggressive: true, copy: copy, copied: copied, originals: originals, known: known)
    }

    /// The result each of `files` is, from Recent or else the log: the one that put this very version
    /// there. One from before 0.2.4 does not say which it put; the newest under that name stands in.
    /// `named`: the files another version of which was a result. `found` hears of those in Recent
    /// before the log is read.
    private func ownResults(for files: [URL], versions: [String: FileVersion], found: ([OptimisationResult]) -> Void = { _ in }) async -> (results: [URL: OptimisationResult], named: Set<URL>) {
        var others = Set<URL>()
        func find(in results: [OptimisationResult]) -> [URL: OptimisationResult] {
            let named = Dictionary(grouping: results) { $0.output.standardizedFileURL }
            return files.reduce(into: [:]) { mine, file in
                let these = named[file.standardizedFileURL] ?? [], there = versions[file.path] ?? .asked(file)
                if !these.isEmpty { others.insert(file) }
                mine[file] = these.first { $0.placed == there } ?? these.first.flatMap { $0.placed == nil ? $0 : nil }
            }
        }
        // A batch can be larger than the 30 entries kept in the menu.
        let recent = find(in: recent)
        found(Array(recent.values))
        guard files.contains(where: { recent[$0] == nil }) else { return (recent, others) }
        let logged = find(in: await service.recentResults(limit: .max))
        return (recent.merging(logged) { first, _ in first }, others)
    }

    /// Whether the file on the clipboard, `there` now, is the one L'Esclop wrote there and the one
    /// `result` put in place, and no earlier run was in doubt.
    nonisolated private static func isKnown(_ result: OptimisationResult?, there: FileVersion, written: FileVersion?) -> Bool {
        guard let result, result.staysHere != true else { return false }
        return result.placed == there && written == there
    }

    /// A file L'Esclop saved from copied pixels (it is optimised in place; the backup is the copy).
    nonisolated static func isCopiedImage(_ file: URL) -> Bool {
        file.standardizedFileURL.path.hasPrefix(Clipboard.folder.standardizedFileURL.path + "/")
    }

    // MARK: Menu

    /// "Optimise Files…": files or folders chosen in an open panel. Many go to the batch window.
    public func chooseFiles() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = Strings.text("Optimise")
        panel.message = Strings.text("Choose images, videos, PDFs, audio or folders to optimise.")
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK else { return }
        optimiseChosen(panel.urls)
    }

    /// Files and folders (searched recursively) to optimise as if dropped. Folders past the
    /// batch threshold ask once, as Finder's Quick Actions do (`FinderServices.confirmed`).
    public func optimiseChosen(_ urls: [URL]) {
        let files = PathInput.expand(urls, recursive: true).filter { MediaKind.of($0) != nil }
        guard !files.isEmpty else { return notice(Strings.text("Nothing to optimise"), Strings.text("Choose images, videos, PDFs or audio files.")) }
        let versions = PathInput.versions(of: files)
        guard foldersConfirmed(files, in: urls) else { return }
        optimise(files, origin: .app, versions: versions)
    }

    /// False when `urls` hold folders, `files` from them are past the batch threshold, and the
    /// person did not confirm: folders are optimised in place, recursively.
    func foldersConfirmed(_ files: [URL], in urls: [URL]) -> Bool {
        guard files.count > batchThreshold, let place = FinderServices.folders(in: urls) else { return true }
        return confirmFolders(Strings.format("Optimise %d files in %@?", files.count, place), Strings.text("Optimise"))
    }

    // MARK: Drop zone

    /// A drop on the zone: on the plain tile (`zone` nil) or on a preset zone. Promised and
    /// downloaded files go ahead as they arrive (the promises are asked for now, during the drop).
    func takeDrop(
        _ intake: DropIntake, harder: Bool, keepOriginals: Bool, zone: String?,
        download: @escaping @Sendable (URL, WebDownload.Terms) async throws -> URL = { try await WebDownload.fetch($0, terms: $1) }
    ) {
        // Promised and web files show a working card until the last one arrives; Stop stops them.
        // A lone address shows its share received.
        let card = intake.remoteCount > 0 ? downloadCard(named: intake.remoteName, origin: .dropZone) : nil
        let progress: @Sendable (Double) -> Void = (intake.remoteCount == 1 ? card?.downloadProgress : nil) ?? { _ in }
        let terms = WebDownload.Terms(progress: progress)
        // The workflows too: a folder question or a download gives time to save others.
        let preset = zone.map { HeldPipeline($0, in: service.context.pipelines) }
        let triggered = preset == nil && !harder ? pipelines(for: .dropZone) : []
        let stop = intake.resolve(download: { try await download($0, terms) }, waiting: { [weak self] left in
            if left == 0, let card { self?.downloaded(card) }
        }) { [self] files, failures in
            if let failure = failures.first {
                notice(Strings.text("Could not get the dropped file"), CardPresentation.message(for: failure))
                guard !files.isEmpty else { return }
            }
            let chosen = intake.chosen.covering(files)
            if let preset {
                runPresetZone(preset, on: chosen, keepOriginals: keepOriginals)
            } else {
                optimiseDropped(chosen, harder: harder, keepOriginals: keepOriginals, triggered: triggered)
            }
        }
        card?.cancelWork = stop
    }

    /// `keepOriginals` (⌥ held at the drop): every original stays as it is.
    public func optimiseDropped(_ urls: [URL], harder: Bool, keepOriginals: Bool = false) {
        optimiseDropped(ChosenFiles(urls), harder: harder, keepOriginals: keepOriginals, triggered: pipelines(for: .dropZone))
    }

    /// `triggered`: the drop zone's pipelines as they were at the drop.
    func optimiseDropped(_ chosen: ChosenFiles, harder: Bool, keepOriginals: Bool, triggered: [Pipeline]) {
        // Before any question: a folder's files as they are now.
        let (files, versions) = chosen.media()
        guard !files.isEmpty else { return notice(Strings.text("Nothing to optimise"), Strings.text("Drop images, videos, PDFs or audio files.")) }
        // A folder dropped here or on the Dock icon asks as Finder's action does.
        guard foldersConfirmed(files, in: chosen.urls) else { return }
        // Harder is a plain optimisation the person asked for; a plain drop runs a drop-zone pipeline.
        let triggered = harder ? [] : triggered
        optimiseDrop(files, aggressive: harder, keepOriginals: keepOriginals, versions: versions, pipeline: { Self.first(of: triggered, for: $0) })
    }

    /// With `keepOriginals`, a plain optimisation writes beside the original, whatever the "go"
    /// setting says (a folder template can name the original too). A pipeline has its own place
    /// for each step, so it runs on a copy made beside the original; `dropCopySettled` removes that copy
    /// when the pipeline wrote its result elsewhere.
    private func optimiseDrop(_ files: [URL], aggressive: Bool, keepOriginals: Bool, versions: [String: FileVersion], held: [String: HeldPipeline] = [:], pipeline: @escaping (URL) -> Pipeline?) {
        let choice: OptimiseChoice?
        if files.count > 1, files.allSatisfy({ pipeline($0) == nil }) {
            guard let selected = chooseBatch(files, aggressive) else { return }
            choice = selected
        } else {
            choice = nil
        }
        guard keepOriginals else {
            return optimise(files, origin: .dropZone, aggressive: aggressive, copy: nil, versions: versions, held: held, adjust: { choice?.apply(to: &$0.request) }, pipeline: pipeline)
        }
        // For those that go away afterwards.
        let uploads = uploadsAutomatically(factory.job(for: files[0], origin: .dropZone), held: nil)
        Task {
            let protected = await Task.detached { ProtectedOriginals(files) }.value
            var sources: [URL] = [], known: [String: FileVersion] = [:]
            for file in files {
                guard let triggered = pipeline(file) else {
                    sources.append(file)
                    continue
                }
                do {
                    // A watched folder must not take the copy for a new file to optimise.
                    let copy = try OutputPlanner.destination(for: file, location: .sameFolder, suffix: "optimised")
                    noteWritten([copy])
                    var madeFrom = versions[file.path]
                    let version: FileVersion?
                    do {
                        version = try await Self.copy(file, to: copy, asked: madeFrom)
                    } catch where !uploads && !triggered.sendsFiles {
                        // Not what was dropped: worked on all the same, and it stays here.
                        madeFrom = FileVersion(file)
                        version = try await Self.copy(file, to: copy)
                        known[copy.path] = .never
                    }
                    noteWritten([copy])
                    dropCopies[copy.standardizedFileURL.path] = (file, version, madeFrom)
                    sources.append(copy)
                } catch {
                    notice(Strings.format("Could not copy %@", file.lastPathComponent), CardPresentation.message(for: error))
                }
            }
            guard !sources.isEmpty else { return }
            optimise(sources, origin: .dropZone, aggressive: aggressive, copy: nil, versions: versions, known: known, held: held, adjust: {
                choice?.apply(to: &$0.request)
                $0.request.location = .sameFolder
                $0.request.locationFromSettings = false
                $0.request.protectedOriginals = protected
            }, pipeline: pipeline)
        }
    }

    /// Once the pipeline has written elsewhere, compare and new choices use the retained
    /// original. A move or rename may already have consumed the working copy.
    /// A failed or cancelled run keeps the copy: what it holds may be what the earlier steps made.
    nonisolated static func dropCopySettled(_ result: OptimisationResult, workingCopy copy: URL, version: FileVersion?, of original: URL, madeFrom: FileVersion? = nil) -> OptimisationResult {
        guard result.backup == nil, result.output.standardizedFileURL != copy.standardizedFileURL,
              !result.steps.contains(ResultSummary.alsoWroteStep(copy))
        else { return result }
        // A file someone saved under the copy's name meanwhile stays.
        Occupant.withdraw(version, at: copy)
        var settled = result
        settled.source = original
        settled.madeFrom = madeFrom
        return settled
    }

    /// Copies off the main thread. The copy beside the original is "photo-optimised.jpg",
    /// the default same-folder name, whatever `sameFolderNameTemplate` says.
    /// Returns the version put there.
    nonisolated static func copy(_ file: URL, to copy: URL, asked: FileVersion? = nil) async throws -> FileVersion? {
        try MadeFile.copy(of: file, to: copy, asked: asked).version
    }

    /// The saved pipelines with this trigger, by name: read once per copy or drop.
    func pipelines(for trigger: PipelineTrigger) -> [Pipeline] {
        ((try? service.context.pipelines.pipelines(triggeredBy: trigger)) ?? [])
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// The one that runs on `file` instead of the plain optimisation: the first with steps for its kind.
    nonisolated static func first(of pipelines: [Pipeline], for file: URL) -> Pipeline? {
        guard let kind = MediaKind.of(file) else { return nil }
        return pipelines.first { !$0.steps(for: kind).isEmpty }
    }

    /// Files dropped on a preset zone: the pipeline runs on each, through the usual floating
    /// results, or the batch window from `batchWindowFrom` files, like a plain drop.
    public func runPresetZone(_ name: String, on urls: [URL], keepOriginals: Bool = false) {
        runPresetZone(HeldPipeline(name, in: service.context.pipelines), on: ChosenFiles(urls), keepOriginals: keepOriginals)
    }

    /// `held`: the preset as it was at the drop. One that could not be read fails on each file's
    /// card, saying why.
    func runPresetZone(_ held: HeldPipeline, on chosen: ChosenFiles, keepOriginals: Bool) {
        let (files, versions) = chosen.media()
        guard !files.isEmpty else { return notice(Strings.text("Nothing to optimise"), Strings.text("Drop images, videos, PDFs or audio files.")) }
        guard foldersConfirmed(files, in: chosen.urls) else { return }
        var zone = (try? held.pipeline.get()) ?? Pipeline(name: held.name, steps: [])
        zone.name = held.name
        optimiseDrop(files, aggressive: false, keepOriginals: keepOriginals, versions: versions, held: [held.name: held], pipeline: { _ in zone })
    }
}
