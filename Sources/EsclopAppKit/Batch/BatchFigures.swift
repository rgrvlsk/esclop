// SPDX-License-Identifier: GPL-3.0-or-later
//
// What the batch window's header and Originals bar show, read from every row. Each progress
// event changes a row, and a batch of small files sends hundreds a second. While files run, the
// figures are read again at most once per `interval`; the end of the batch, and every change
// after it (a restore, a row run again), shows at once.

import AppKit
import Observation
import SwiftUI

@MainActor @Observable
final class BatchFigures {
    struct Shown: Equatable {
        var info: BatchPresentation
        var isRunning: Bool
        var canRestore: Bool
        var hasFailed: Bool
        var hasFinished: Bool
        /// The backups the Originals bar offers, once nothing runs.
        var backups: [URL]

        @MainActor init(_ batch: Batch) {
            info = BatchPresentation(batch: batch)
            isRunning = batch.isRunning
            backups = isRunning ? [] : batch.restorable.compactMap { $0.result?.backup }
            canRestore = isRunning ? batch.rows.contains(where: \.canRestore) : !backups.isEmpty
            hasFailed = batch.failed > 0
            hasFinished = batch.finished > 0
        }
    }

    private(set) var shown: Shown
    @ObservationIgnored private let batch: Batch
    @ObservationIgnored private let interval: Duration
    @ObservationIgnored private var lastRead: ContinuousClock.Instant?
    @ObservationIgnored private var lastMove: ContinuousClock.Instant?
    @ObservationIgnored private var isDue = false
    @ObservationIgnored private var isWatchingEnd = false

    init(_ batch: Batch, interval: Duration = .milliseconds(100)) {
        self.batch = batch
        self.interval = interval
        shown = Shown(batch)
        follow()
    }

    /// Reads the rows now: for what must not wait, as Pause.
    func refresh() {
        lastRead = .now
        follow()
    }

    private func follow() {
        let next = withObservationTracking { Shown(batch) } onChange: { [weak self] in
            // Called before the row changes: the read waits for the next turn.
            Task { @MainActor in self?.rowsChanged() }
        }
        if next != shown { show(next) }
        if next.isRunning, !isWatchingEnd { watchEnd() }
    }

    /// A change of the saving moves the whole header, the Originals bar and the list with the bar.
    /// While small files end faster than that takes, only the bar and the saving move
    /// (`BatchHeader`): the words would never finish their fade.
    private func show(_ next: Shown) {
        let changes = next.info.barEnd != shown.info.barEnd
        let isRapid = shown.isRunning && next.isRunning && lastMove.map { .now - $0 < Motion.barDuration } ?? false
        if changes { lastMove = .now }
        let moves = changes && !isRapid && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        withAnimation(moves ? Motion.bar : nil) { shown = next }
    }

    /// Shows the end of the batch without waiting for the interval. It follows one unfinished row
    /// at a time, the last: files run in order, so it seldom changes before the end.
    private func watchEnd() {
        guard let row = batch.rows.last(where: \.isRunning) else {
            isWatchingEnd = false
            refresh()
            return
        }
        isWatchingEnd = true
        withObservationTracking { _ = row.state } onChange: { [weak self] in
            Task { @MainActor in self?.watchEnd() }
        }
    }

    /// The first change after a quiet spell shows at once. Later ones share the read at the end of
    /// the interval, so none is lost; an idle window does no work.
    private func rowsChanged() {
        guard shown.isRunning else { return refresh() }
        guard !isDue else { return }
        isDue = true
        let next = lastRead.map { $0 + interval } ?? .now
        Task { [weak self] in
            try? await Task.sleep(until: next, clock: .continuous)
            self?.isDue = false
            self?.refresh()
        }
    }
}
