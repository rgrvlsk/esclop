// SPDX-License-Identifier: GPL-3.0-or-later
//
// The originals L'Esclop keeps (`BackupStore`), for the Originals window: every backup still
// there, not only the last twelve results the menu lists, each restorable through the same
// `AppModel.restore` as a card, Recent and Compare.

import EsclopCore
import EsclopIPC
import Foundation
import Observation

/// One kept original and the result it can undo.
struct OriginalItem: Identifiable, Sendable {
    let entry: BackupEntry
    /// The logged result with this backup, or one rebuilt from the manifest when the log no
    /// longer has it (cleared names, older than the log keeps).
    let result: OptimisationResult
    /// The original is at its place already (restored before): nothing to put back.
    let inPlace: Bool

    var id: UUID { entry.id }
}

@MainActor @Observable
final class OriginalsModel {
    private(set) var items: [OriginalItem] = []
    private(set) var loaded = false
    /// The names of the originals the last removal could not delete; the window says so.
    var removalFailures: [String] = []
    @ObservationIgnored let app: AppModel
    /// Reads the list again when a backup is added or pruned while the window is open, by the
    /// app, the CLI or an agent.
    @ObservationIgnored private var watcher: FolderWatcher?
    /// Counts the loads, so one that ends after a newer one does not put an older list back.
    @ObservationIgnored private(set) var loads = 0
    /// The newest load is still reading.
    @ObservationIgnored private var loading = false
    /// The backups changed since that load began: read them once more after it.
    @ObservationIgnored private var changed = false

    init(app: AppModel) {
        self.app = app
    }

    var store: BackupStore { BackupStore(root: app.service.context.locations.backups) }
    var totalBytes: Int { items.reduce(0) { $0 + $1.entry.bytes } }
    var retentionDays: Int { EsclopSettings.backupRetentionDays.value(in: app.settings) }

    /// What a load reads. Tests swap it for one that waits.
    @ObservationIgnored var read: @Sendable (BackupStore, ResultsLog) -> [OriginalItem] = { store, log in
        let present = store.entries(workers: OriginalsModel.workers).filter { FileManager.default.fileExists(atPath: $0.backup.path) }
        return OriginalsModel.items(present, log: log)
    }

    /// The threads one load reads with. ponytail: more finish little sooner and take the cores
    /// from a batch that runs meanwhile.
    nonisolated static let workers = 4

    /// Reads the backups and the log off the main actor. It never waits for a load under way: one
    /// can hang on a volume that stopped answering, and this one may no longer need that volume.
    func load() async {
        loads += 1
        (loading, changed) = (true, false)
        let (read, store, log, load) = (read, store, app.service.results, loads)
        let list = await Task.detached(priority: .userInitiated) { read(store, log) }.value
        guard load == loads else { return }
        items = list
        loaded = true
        loading = false
        if changed { Task { await follow() } }
    }

    /// Reads the list again after a change on disk. While a load runs it only notes the change,
    /// however many come: each would otherwise start a load that makes the one before it stale,
    /// and a batch over many originals would never show a list.
    func follow() async {
        if loading { changed = true } else { await load() }
    }

    /// While the window is open. ponytail: each load reads every manifest and the log again, one
    /// load after another while a batch runs. Keep the manifests by date if that ever shows.
    func watch() {
        let root = store.root
        _ = try? Paths.ensure(root)
        let watcher = FolderWatcher(everyChange: true) { [weak self] _, _ in
            Task { @MainActor in await self?.follow() }
        }
        watcher.start([root])
        self.watcher = watcher
    }

    func stopWatching() {
        watcher?.stop()
        watcher = nil
    }

    nonisolated static func items(_ entries: [BackupEntry], log: ResultsLog) -> [OriginalItem] {
        // ponytail: the whole log, once per load; it keeps eight days of results.
        let logged = Dictionary(log.recent(limit: .max).compactMap { result in result.backup.map { ($0.standardizedFileURL.path, result) } }, uniquingKeysWith: { newest, _ in newest })
        return entries.concurrentMap(workers: workers) { entry in
            if let result = logged[entry.backup.standardizedFileURL.path], entry.matches(result) {
                return OriginalItem(entry: entry, result: result, inPlace: isInPlace(entry))
            }
            let output = entry.output ?? entry.original
            let kind = MediaKind.of(entry.original) ?? .image
            // A backup with no output named (a file a template's output replaced) matches no
            // size, so what is there always goes to the Trash. ponytail: its restored card then
            // calls that file an edited version; give the no-output case its own words if
            // templates overwriting files get common.
            let bytesAfter = entry.output == nil ? -1 : FileStatus(output)?.size ?? 0
            // The backup is made before the encode, so its time would call the result an edit
            // after a long encode (with the names cleared, or older than the log keeps). The
            // manifest is written again once the result is in place (`BackupStore.setOutput`):
            // that is its finish, and anything changed after it still goes to the Trash.
            // ponytail: the rebuilt result keeps the backup's id, never a cleared line's (two files
            // of one size would swap them), so restoring it leaves the cleared line in the totals.
            let result = OptimisationResult(
                id: entry.id, source: entry.original, output: output, backup: entry.backup, kind: kind,
                bytesBefore: entry.bytes, bytesAfter: bytesAfter,
                startedAt: entry.createdAt, finishedAt: entry.output == nil ? entry.createdAt : BackupStore.placedAt(entry) ?? entry.createdAt,
                requestID: entry.requestID
            )
            return OriginalItem(entry: entry, result: result, inPlace: isInPlace(entry))
        }
    }

    /// The file at the original's path is the original again: its size, and no converted output
    /// beside it. ponytail: size only, as `holdsOutput` judges by size and date.
    nonisolated static func isInPlace(_ entry: BackupEntry) -> Bool {
        isInPlace(original: entry.original, bytes: entry.bytes, output: entry.output)
    }

    /// The same for a result: `AppModel.putBack` skips an original already back.
    nonisolated static func isInPlace(original: URL, bytes: Int, output: URL?) -> Bool {
        let fm = FileManager.default
        guard FileStatus(original)?.size == bytes, fm.fileExists(atPath: original.path) else { return false }
        // Equal as they are, as in most entries: no need to standardise both.
        guard let output, output != original, output.standardizedFileURL != original.standardizedFileURL else { return true }
        return !fm.fileExists(atPath: output.path)
    }

    func restore(_ items: [OriginalItem]) async {
        if await app.restore(items.filter { !$0.inPlace }.map(\.result)) > 0 { await load() }
    }

    /// Deletes kept originals: they can no longer be restored. The ones that could not be
    /// deleted are named in `removalFailures`.
    func remove(_ items: [OriginalItem]) async {
        let (store, entries) = (store, items.map(\.entry))
        removalFailures = await Task.detached(priority: .userInitiated) {
            entries.compactMap { entry in
                do {
                    try store.delete(entry)
                    return nil
                } catch {
                    return entry.original.lastPathComponent
                }
            }
        }.value
        await load()
    }

    func removeAll() async { await remove(items) }

    /// The original where it is once back in place, the kept copy otherwise.
    func reveal(_ items: [OriginalItem]) {
        app.reveal(items.map { $0.inPlace ? $0.entry.original : $0.entry.backup })
    }

    /// The selected items, in the list's order.
    func items(_ ids: Set<OriginalItem.ID>) -> [OriginalItem] {
        items.filter { ids.contains($0.id) }
    }
}
