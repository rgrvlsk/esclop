// SPDX-License-Identifier: GPL-3.0-or-later
//
// What the batch window does to the rows selected in it: optimise again with a format or a
// compression, crop to a shape, scale down, restore, try again. Each row runs again through its
// own Try again (`BatchRow.runAgain`), from its original, with the options popover's choices.

import AppKit
import EsclopCore
import EsclopIPC
import Foundation

extension AppModel {
    static func askBatchOptions(_ files: [URL], harder: Bool) -> OptimiseChoice? {
        let alert = NSAlert()
        alert.messageText = Strings.format("%d files", files.count)
        let kinds = Set(files.compactMap(MediaKind.of))
        let formats = kinds.count == 1 ? OptionsModel.formats(for: kinds.first) : []
        let format = NSPopUpButton()
        format.addItems(withTitles: [Strings.text("Keep original format")] + formats.map(\.displayName))
        let compression = NSPopUpButton()
        let choices = OptimiseChoice.Compression.allCases
        compression.addItems(withTitles: choices.map(\.title))
        compression.selectItem(at: choices.firstIndex(of: harder ? .aggressive : .adaptive) ?? 0)
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        for (key, control) in [("Format", format), ("Compression", compression)] {
            if control === format && formats.isEmpty { continue }
            let title = Strings.text(key)
            control.setAccessibilityLabel(title)
            stack.addArrangedSubview(NSTextField(labelWithString: title))
            stack.addArrangedSubview(control)
            control.widthAnchor.constraint(equalToConstant: 260).isActive = true
        }
        stack.frame.size = stack.fittingSize
        alert.accessoryView = stack
        alert.addButton(withTitle: Strings.text("Continue"))
        alert.addButton(withTitle: Strings.text("Cancel"))
        NSApp.activate()
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        let index = format.indexOfSelectedItem
        return OptimiseChoice(format: index > 0 ? formats[index - 1] : nil, compression: choices[compression.indexOfSelectedItem])
    }

    /// Only the copies named when the user confirmed, even if a row has since run again.
    func removeBatchOriginals(_ backups: [URL], from batch: Batch) async {
        let store = BackupStore(root: service.context.locations.backups)
        let failures = await Task.detached(priority: .userInitiated) {
            backups.filter { url in
                let folder = url.deletingLastPathComponent()
                guard let id = UUID(uuidString: folder.lastPathComponent),
                      let entry = store.entry(id: id), entry.id == id,
                      entry.backup.standardizedFileURL == url.standardizedFileURL,
                      folder.standardizedFileURL == store.root.appendingPathComponent(id.uuidString, isDirectory: true).standardizedFileURL
                else { return true }
                do { try store.delete(entry); return false } catch { return true }
            }
        }.value
        let removed = Set(backups).subtracting(failures)
        for row in batch.rows {
            if let url = row.result?.backup, removed.contains(url) { row.backupRemoved() }
        }
        if !failures.isEmpty {
            notice(failures.count == 1 ? Strings.text("Could not remove 1 original") : Strings.format("Could not remove %d originals", failures.count),
                   failures.map(\.lastPathComponent).formatted(.list(type: .and)))
        }
    }

    /// Runs the rows again from their originals, each with the change `change` gives for its
    /// original (the backup while a result stands; nil leaves that row as it is). A row's result
    /// is put back first, so nothing is compressed twice; a row whose restore fails keeps its
    /// result and says why. Rows at work are left alone. Returns how many `change` left as they
    /// were.
    @discardableResult
    public func rerun(_ rows: [BatchRow], _ change: @escaping (_ original: URL) async -> ((inout OptimisationJob) -> Void)?) async -> Int {
        var unchanged = 0
        // The files as they were when the selection was made: a row's turn comes after the others'.
        let asked = Dictionary(rows.map { ($0.source.path, FileVersion.asked($0.source)) }) { first, _ in first }
        let optimised = Set(rows.filter { $0.result?.backup != nil }.map(\.id))
        for row in rows where row.isFinished {
            guard let change = await change(row.result?.backup ?? row.source) else {
                unchanged += 1
                continue
            }
            let besideOriginal = row.result.map {
                $0.backup == nil && $0.output.standardizedFileURL != $0.source.standardizedFileURL
            } ?? false
            // What the row knows of its original; nothing after a failure, as Try again.
            var known: FileVersion?, staysHere = false
            if case let .done(result) = row.state {
                if result.backup != nil {
                    await restore(row)
                    guard case .restored = row.state else { continue }
                } else {
                    // Written beside its original, which is untouched: the new result replaces
                    // this one in Recent and the saving, as a card's re-run does.
                    known = result.madeFrom ?? .never
                    forget(result)
                    service.results.append([], withdrawing: [result], wait: false)
                }
            }
            switch row.state {
            case let .restored(result):
                known = row.sourceVersion ?? .never
                staysHere = result.staysHere == true
            case let .done(result): staysHere = result.staysHere == true
            case .unchanged: known = row.sourceVersion ?? .never
            case .waiting, .working, .failed, .cancelled: break
            }
            let source = row.source
            // Put back since, here or from another window: the original as it came back.
            let version = (optimised.contains(row.id) ? row.sourceVersion : asked[source.path]) ?? .never
            row.runAgain? { [known, staysHere] job in
                job.request.askedVersions = [source.path: version]
                if let known { job.request.knownVersion = known }
                if staysHere { job.request.staysHere = true }
                // A selection is a new operation, like reprocessing a card. Only Retry
                // should replay a workflow (including scripts and uploads).
                if case .upload = job.operation { job.operation = .optimise }
                if case .pipeline = job.operation {
                    job.operation = .optimise
                    if besideOriginal, job.request.location == .inPlace {
                        job.request.location = .sameFolder
                        job.request.locationFromSettings = false
                    }
                }
                change(&job)
            }
        }
        return unchanged
    }

    /// Optimise Again With: one of the options popover's formats for every row; the rest of how
    /// each ran stays.
    public func rerun(_ rows: [BatchRow], as format: OutputFormat) async {
        await rerun(rows) { _ in { $0.request.format = format } }
    }

    /// Optimise Again With: one of the popover's compressions for every row.
    public func rerun(_ rows: [BatchRow], compression: OptimiseChoice.Compression) async {
        await rerun(rows) { _ in { $0.request.quality = compression.quality } }
    }

    /// The card's Crop choices: a shape, at the file's own resolution.
    public func crop(_ rows: [BatchRow], to aspect: CropAspect) async {
        guard case let .ratio(width, height) = aspect else { return }
        await rerun(rows) { _ in { $0.request.crop = CropSize(aspectRatio: "\(width):\(height)") } }
    }

    /// The card's Downscale choices: a long side in pixels, or Half. A file the long side would
    /// not make smaller (the card does not offer it) stays as it is, and a notice counts those.
    public func downscale(_ rows: [BatchRow], longSide: Int?) async {
        let left = await rerun(rows) { original in
            let facts = await FileFacts.read(original)
            let long = Double(max(facts.width ?? 0, facts.height ?? 0))
            let factor = longSide.map { Double($0) / long } ?? 0.5
            guard factor < 1, OptionsModel.sizePresets(for: facts).contains(where: { $0.factor == factor }) else { return nil }
            return { $0.request.downscale = factor }
        }
        if left > 0 { notice(left == 1 ? Strings.text("1 left as it was") : Strings.format("%d left as they were", left), "") }
    }

    /// The batch footer's Retry All Failed.
    public func retryFailed(_ batch: Batch) {
        for row in batch.retriable { row.retry() }
    }
}
