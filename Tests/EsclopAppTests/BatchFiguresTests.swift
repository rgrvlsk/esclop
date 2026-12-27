// SPDX-License-Identifier: GPL-3.0-or-later
//
// What keeps the batch window cheap while files run: the header's figures are read from the rows
// at most once per interval and always end on the last state, the window's own body follows no
// row, and the language of the copy is worked out once.

import EsclopCore
@testable import EsclopAppKit
import Foundation
import Observation
import os
import Testing

@MainActor
@Suite struct BatchFiguresTests {
    func batch(_ count: Int) -> Batch {
        let batch = Batch(origin: .dropZone)
        for number in 1 ... count { batch.add(URL(fileURLWithPath: "/tmp/\(number).png"), bytes: 100) }
        return batch
    }

    @Test func theFirstChangeShowsAndTheNextOnesWait() async throws {
        let batch = batch(4)
        let figures = BatchFigures(batch, interval: .seconds(3600))
        #expect(figures.shown.isRunning)
        #expect(!figures.shown.hasFinished)
        batch.rows[0].state = .unchanged
        #expect(await eventually { figures.shown.hasFinished }, "after a quiet spell a change shows at once")
        batch.rows[1].state = .failed("x")
        try await Task.sleep(for: .milliseconds(50))
        #expect(!figures.shown.hasFailed, "within the interval the figures wait")
        figures.refresh()
        #expect(figures.shown == BatchFigures.Shown(batch), "asked for, they are read now")
        #expect(figures.shown.hasFailed)
    }

    /// The end never waits: the interval is an hour here, and the batch ends inside it, its last
    /// rows out of order.
    @Test func theEndOfTheBatchShowsInsideTheInterval() async {
        let batch = batch(4)
        let figures = BatchFigures(batch, interval: .seconds(3600))
        batch.rows[0].state = .unchanged
        #expect(await eventually { figures.shown.hasFinished })
        for number in [3, 1, 2] {
            batch.rows[number].state = .working(0.5)
            await Task.yield()
            #expect(figures.shown.isRunning)
            batch.rows[number].state = .unchanged
            await Task.yield()
        }
        #expect(await eventually { !figures.shown.isRunning })
        #expect(figures.shown == BatchFigures.Shown(batch))
        // After the end nothing waits: a restore, a row run again, and its own end.
        batch.rows[2].state = .failed("x")
        #expect(await eventually { figures.shown.hasFailed })
        batch.rows[2].state = .waiting
        #expect(await eventually { figures.shown.isRunning })
        batch.rows[2].state = .cancelled
        #expect(await eventually { !figures.shown.isRunning && figures.shown == BatchFigures.Shown(batch) })
    }

    /// Restore All while files run: the stopped files, then each original back, all inside the
    /// interval.
    @Test func restoreAllShowsInsideTheInterval() async throws {
        let harness = Harness(delay: .milliseconds(300), gate: WorkGate(limit: 1))
        harness.model.optimise((1 ... 5).map { harness.temp.file("file \($0).png", bytes: 1000) }, origin: .dropZone)
        let batch = try #require(harness.model.batch)
        #expect(await eventually { batch.optimised >= 1 })
        let figures = BatchFigures(batch, interval: .seconds(3600))
        await harness.model.restoreAll(batch)
        #expect(await eventually { figures.shown == BatchFigures.Shown(batch) })
        #expect(!figures.shown.isRunning)
        #expect(figures.shown.info.counts.contains("restored"))
    }

    @Test func theLastStateAlwaysShows() async throws {
        let batch = batch(60)
        let figures = BatchFigures(batch)
        for (number, row) in batch.rows.enumerated() {
            row.state = .working(0.5)
            await Task.yield()
            row.state = number.isMultiple(of: 7) ? .failed("x") : .unchanged
            if number.isMultiple(of: 10) { try await Task.sleep(for: .milliseconds(15)) }
        }
        #expect(await eventually { figures.shown == BatchFigures.Shown(batch) })
        #expect(!figures.shown.isRunning)
        // Run again after it ended, and stopped: the figures still follow.
        batch.rows[0].state = .waiting
        #expect(await eventually { figures.shown.isRunning })
        batch.rows[0].state = .cancelled
        #expect(await eventually { !figures.shown.isRunning && figures.shown == BatchFigures.Shown(batch) })
    }

    @Test func theOriginalsBarFollowsTheBackups() async throws {
        let harness = Harness()
        let batch = batch(2)
        let backup = harness.temp.file("backup.png", bytes: 10)
        let source = batch.rows[0].source
        let figures = BatchFigures(batch)
        batch.rows[0].state = .done(OptimisationResult(
            source: source, output: source, backup: backup, kind: .image, bytesBefore: 100, bytesAfter: 40, startedAt: Date(), finishedAt: Date()
        ))
        #expect(await eventually { figures.shown.canRestore })
        #expect(figures.shown.backups.isEmpty, "the bar waits for the batch to end")
        batch.rows[1].state = .unchanged
        #expect(await eventually { figures.shown.backups == [backup] })
        try FileManager.default.removeItem(at: backup)
        batch.rows[0].backupRemoved()
        #expect(await eventually { figures.shown.backups.isEmpty && !figures.shown.canRestore })
    }

    /// The list is in the window's body: if that read a row's state, each progress event would
    /// draw every row again. Selected rows are read by the bar under the list alone.
    @Test(arguments: [false, true]) func theWindowsBodyFollowsNoRow(selected: Bool) {
        let harness = Harness()
        let batch = batch(5)
        let view = BatchView(batch: batch, app: harness.model, selection: selected ? Set(batch.rows.map(\.id)) : [])
        let ran = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking { _ = view.body } onChange: { ran.withLock { $0 = true } }
        for row in batch.rows { row.state = .working(0.5) }
        for row in batch.rows { row.state = .unchanged }
        #expect(!ran.withLock { $0 })
        batch.add(URL(fileURLWithPath: "/tmp/new.png"), bytes: 100)
        #expect(ran.withLock { $0 }, "a new file does change the list")
    }

    @Test func theLocaleIsFoundOnceUntilTheRegionChanges() {
        let center = NotificationCenter()
        let found = OSAllocatedUnfairLock(initialState: 0)
        let cache = LocaleCache(center: center) {
            Locale(identifier: found.withLock { $0 += 1; return $0 } == 1 ? "en" : "ca_ES")
        }
        #expect(cache.locale.identifier == "en")
        #expect(cache.locale.identifier == "en")
        #expect(found.withLock { $0 } == 1)
        center.post(name: NSLocale.currentLocaleDidChangeNotification, object: nil)
        #expect(cache.locale.identifier == "ca_ES")
        #expect(cache.locale.identifier == "ca_ES")
        #expect(found.withLock { $0 } == 2)
    }

    /// Strings are looked up on any thread, also as the region changes: nobody gets a value from
    /// before the last change once it was announced.
    @Test func theLocaleChangesWhileStringsAreRead() async {
        let center = NotificationCenter()
        let region = OSAllocatedUnfairLock(initialState: "en_GB")
        let cache = LocaleCache(center: center) { Locale(identifier: region.withLock { $0 }) }
        await withTaskGroup(of: Void.self) { group in
            for _ in 0 ..< 4 { group.addTask { for _ in 0 ..< 2000 { _ = cache.locale } } }
            group.addTask {
                for number in 1 ... 200 {
                    let changed = number.isMultiple(of: 2) ? "en_GB" : "ca_ES"
                    region.withLock { $0 = changed }
                    center.post(name: NSLocale.currentLocaleDidChangeNotification, object: nil)
                    #expect(cache.locale.identifier == changed)
                }
            }
        }
        #expect(cache.locale.identifier == "en_GB")
    }

    /// The tests run in the language `ESCLOP_LANGUAGE` names (`Scripts/test.sh`).
    @Test(.enabled(if: ProcessInfo.processInfo.environment["ESCLOP_LANGUAGE"]?.isEmpty == false))
    func theCopyFollowsTheEnvironment() {
        #expect(Strings.locale == Locale(identifier: ProcessInfo.processInfo.environment["ESCLOP_LANGUAGE"] ?? ""))
    }
}
