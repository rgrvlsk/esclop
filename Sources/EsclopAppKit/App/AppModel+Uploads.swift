// SPDX-License-Identifier: GPL-3.0-or-later
//
// Uploads from the floating results: the Share tab's Upload, and automatic uploads for the
// sources the `uploadAutomatically` setting names, from every result (a batch row shows its own).
// Each upload takes a turn at the upload gate, apart from the jobs', shows its progress on the
// card, can be stopped, and on failure keeps the file and says why, with Upload Again. The link
// goes on the clipboard.

import AppKit
import EsclopCore
import EsclopIPC
import EsclopOptimisers
import Foundation

extension AppModel {
    /// The targets set up in Settings › Uploads.
    public var uploadTargets: [UploadTarget] { UploadTarget.all(in: settings) }

    /// Uploads the card's file to `target` (nil: the default one). With `since` (an automatic
    /// upload, the `uploadAutomatically` setting) the link goes on the clipboard only if nothing
    /// was copied after that change count: the clipboard as the job started.
    public func upload(_ card: ResultCard, to target: String? = nil, since: Int? = nil) {
        upload(card, to: target, since: since, copy: nil)
    }

    func upload(_ card: ResultCard, to target: String?, since: Int?, copy: Result<UploadCopy, EsclopError>?) {
        guard card.draggableFile != nil, card.upload.map({ if case .uploading = $0 { false } else { true } }) ?? true else {
            if case let .success(copy) = copy { copy.remove() }
            return
        }
        forgetUpload(of: card)
        card.uploadTarget = target
        // Stays on screen while it goes.
        card.machine.refreshed(at: now(), hideAfter: nil)
        card.uploadTask = upload(card.shownFile, to: target, on: card, since: since, copy: copy) { [weak self, weak card] in
            guard let self, let card else { return }
            card.uploadTask = nil
            self.settle(card)
        }
        afterChange(card)
    }

    /// The file is about to be another one: an upload under way is of the old one, so it stops, and
    /// neither its outcome nor a link the card already has shows beside the new one.
    func forgetUpload(of view: any ShowsUpload) {
        view.uploadTask?.cancel()
        view.uploadTask = nil
        view.uploadTurn = nil
        view.upload = nil
    }

    /// Uploads `file` at a turn of the upload gate, with its progress and outcome on `view` (a card,
    /// a batch row, or nothing for a result shown nowhere). The link goes on the clipboard; an
    /// automatic upload's (`since`) only if nothing was copied after that change count, and a
    /// batch's links all at once when the batch and its uploads are over. What goes up is `copy`,
    /// or without one the file as it is now (an upload fails if it changes first), never what its path holds when the turn comes.
    @discardableResult
    func upload(
        _ file: URL, to target: String?, on view: (any ShowsUpload)?, batch: Batch? = nil, since: Int? = nil,
        copy: Result<UploadCopy, EsclopError>? = nil, finished: @escaping @MainActor () -> Void = {}
    ) -> Task<Void, Never> {
        let uploader = uploader, gate = uploadGate
        let turn = UUID()
        view?.uploadTurn = turn
        view?.upload = .uploading(fraction: 0)
        if let batch, let since, batch.linksSince == nil { batch.linksSince = since }
        let asked = FileVersion(file)
        let task = Task { [weak self] in
            let sent: Result<UploadCopy, EsclopError> = if let copy { copy } else { await UploadCopy.make(of: file, version: asked) }
            await gate.acquire()
            let outcome: Result<URL, EsclopError>
            do {
                try Task.checkCancellation()
                let link = try await uploader.upload(sent.get().file, of: sent.get().original, to: target) { fraction in
                    Task { @MainActor in
                        guard let view, view.uploadTurn == turn, case let .uploading(current) = view.upload, fraction > current else { return }
                        view.upload = .uploading(fraction: fraction)
                    }
                }
                outcome = .success(link)
            } catch {
                outcome = .failure(Task.isCancelled ? .cancelled : .wrap(error))
            }
            if case let .success(copy) = sent { copy.remove() }
            await gate.release()
            guard let self else { return }
            // The view shows another file by now, or the upload of one.
            @MainActor func isStale() -> Bool { view.map { $0.uploadTurn != turn } ?? false }
            guard !isStale() else {
                if let batch { self.copyLinks(of: batch) }
                return
            }
            switch outcome {
            case let .success(link):
                if batch != nil {
                    view?.upload = .uploaded(link, copied: true)
                    self.announce(Strings.format("%@ uploaded", file.lastPathComponent))
                } else {
                    // On the clipboard before the card says so; "link ready" when it stayed off.
                    let copied = await self.copyToClipboard(links: [link], since: since)
                    guard !isStale() else { return }
                    view?.upload = .uploaded(link, copied: copied)
                    self.announce(copied
                        ? Strings.format("%@ uploaded, the link is on the clipboard", file.lastPathComponent)
                        : Strings.format("%@ uploaded", file.lastPathComponent))
                }
            case .failure(.cancelled):
                view?.upload = nil
            case let .failure(error):
                view?.upload = .failed(CardPresentation.message(for: error))
                // A result shown nowhere (a quiet pipeline) has no other place to say why; the
                // notice is heard as it comes.
                if view == nil {
                    self.notice(Strings.format("%@ was not uploaded", file.lastPathComponent), CardPresentation.message(for: error))
                } else {
                    self.announce(Strings.format("%@ was not uploaded", file.lastPathComponent))
                }
            }
            // Whichever upload ends last, whatever its outcome, puts the batch's links on the clipboard.
            if let batch { self.copyLinks(of: batch) }
            finished()
        }
        view?.uploadTask = task
        return task
    }

    /// Copy Link: the link on the clipboard as L'Esclop's own, whatever it holds (the person asked).
    public func copyLink(_ link: URL) {
        Task { await copyToClipboard(links: [link]) }
    }

    /// A batch's links, one per line in row order and then its pipelines' upload steps' links,
    /// once the batch has ended and none of its uploads is still going; only if nothing was
    /// copied since its first job started (`Batch.linksSince`).
    func copyLinks(of batch: Batch) {
        guard !batch.isRunning, !batch.rows.contains(where: { if case .uploading = $0.upload { true } else { false } }) else { return }
        let links = batch.rows.compactMap { row -> URL? in if case let .uploaded(link, _) = row.upload { link } else { nil } } + batch.pipelineLinks
        guard !links.isEmpty else { return }
        let since = batch.linksSince
        Task {
            // Kept off the clipboard (something was copied meanwhile): each row says the link is ready.
            guard await !copyToClipboard(links: links, since: since) else { return }
            for row in batch.rows { if case let .uploaded(link, _) = row.upload { row.upload = .uploaded(link, copied: false) } }
        }
    }

    /// A pipeline's upload step's link: with its batch's links when the batch ends, else on the
    /// clipboard at once; either way only if nothing was copied after `since`, the clipboard as
    /// the job started (#61's rule for automatic uploads).
    func pipelineLink(_ link: URL, since: Int?, batch: Batch?) async {
        guard let batch else {
            await copyToClipboard(links: [link], since: since)
            return
        }
        if let since, batch.linksSince == nil { batch.linksSince = since }
        // ponytail: kept apart from the rows, in the order they came; a row run again adds its
        // new link beside the old one. Key them by row if pipeline batches with uploads get retried.
        batch.pipelineLinks.append(link)
    }

    /// The clipboard's change count as a job starts, for the links it may make later (automatic
    /// uploads, a pipeline's upload step): a copied file's is its copy's. nil when the job makes
    /// none. Read off the main actor; the task starts as the job does.
    func linkBaseline(for job: OptimisationJob, copy: ClipboardCopy?) -> Task<Int, Never>? {
        if let count = copy?.changeCount { return Task { count } }
        let pipelineUploads: Bool = if case let .pipeline(name) = job.operation {
            (try? service.context.pipelines.resolve(name))?.usesUploads ?? false
        } else { false }
        guard pipelineUploads || uploadsAutomatically(job) else { return nil }
        let clipboard = clipboard
        return Task { await clipboard.run { $0.changeCount() } }
    }

    /// Whether this job's results are uploaded on their own (`uploadAutomatically`).
    func uploadsAutomatically(_ job: OptimisationJob) -> Bool {
        if case .upload = job.operation { return false }
        // A pipeline with its own upload step has uploaded already.
        if case let .pipeline(name) = job.operation, (try? service.context.pipelines.resolve(name))?.usesUploads ?? false { return false }
        let sources = EsclopSettings.uploadAutomatically.value(in: settings)
        return sources.contains(job.request.origin.rawValue) && !uploadTargets.isEmpty
    }

    /// The sources automatic uploads can follow, in the order Settings lists them.
    public static let automaticUploadSources: [RequestOrigin] = [.clipboard, .dropZone, .watchedFolder, .finder]
}

/// The file an upload sends, as it was when the upload was asked for. An upload can wait a long
/// time for its turn, and by then the file's path may hold another one: the original put back by
/// Restore, with the place and camera the result left out.
struct UploadCopy: Sendable {
    static var folder: URL { Paths.temporary.appendingPathComponent("uploads", isDirectory: true) }
    /// Copies given to another app, which may still read them after L'Esclop quits.
    static var handedOver: URL { Paths.temporary.appendingPathComponent("handed-over", isDirectory: true) }

    /// In a folder of its own, under the file's name.
    let file: URL
    /// Where the file was: the link's name comes from it.
    let original: URL

    /// ponytail: a clone on the startup disk; from another volume it takes the file's time and
    /// space. Clone inside that volume if large videos on external disks make uploads wait.
    /// `version` is what the file held when the upload was asked for: another one is not
    /// sent, nor any where there was none (nil).
    static func make(of file: URL, version: FileVersion?, in folder: URL = folder) async -> Result<UploadCopy, EsclopError> {
        let copy = UploadCopy(file: folder.appendingPathComponent(UUID().uuidString, isDirectory: true).appendingPathComponent(file.lastPathComponent), original: file)
        do {
            guard let version, FileManager.default.fileExists(atPath: file.path) else { throw EsclopError.fileNotFound(file.path) }
            try Paths.ensure(copy.file.deletingLastPathComponent())
            try FileManager.default.copyItem(at: file.resolvingSymlinksInPath(), to: copy.file)
            // Afterwards, so that it holds for the whole of the copy.
            try version.checkStillThere(file)
            return .success(copy)
        } catch {
            copy.remove()
            return .failure(.wrap(error))
        }
    }

    func remove() { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }

    /// Copies an app that quit during an upload left behind.
    static func removeLeftovers() { try? FileManager.default.removeItem(at: folder) }
}

/// Where an upload shows its progress and outcome: a floating result or a batch window row.
@MainActor protocol ShowsUpload: AnyObject, Sendable {
    var upload: ResultCard.UploadState? { get set }
    var uploadTask: Task<Void, Never>? { get set }
    /// Which upload `upload` is about: an older one no longer changes it.
    var uploadTurn: UUID? { get set }
}
