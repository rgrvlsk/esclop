// SPDX-License-Identifier: GPL-3.0-or-later
//
// Runs inside one version of L'Esclop (accept.py adds it to that checkout's package for the
// build and takes it out again) and writes down what that version did. It judges nothing.
//
//   probe jobs  <jobs.json>  <results.json> [at once]   crops, resizes, fits, PDFs
//   probe watch <spec.json>  <results.json>             screenshots landing in a watched folder
//   probe shots <shots.json> <results.json>            real screenshots of a window of its own
//   probe batch <spec.json>  <results.json>             the batch window over real files
//
// Always run it with ESCLOP_SUPPORT_DIR and ESCLOP_BIN: it refuses to start without them, so it
// can never use the settings, backups or folders of an installed copy.

import AppKit
import CryptoKit
import Darwin
import EsclopCore
import EsclopIPC
import EsclopMCP
import EsclopPipelines
@testable import EsclopAppKit
@testable import EsclopOptimisers
import Foundation
import SwiftUI
import Vision

func sha(_ url: URL) -> String? {
    guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
    return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

func bytes(_ url: URL) -> Int { ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.intValue ?? -1 }

func write(_ value: Any, to path: String) throws {
    try JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys]).write(to: URL(fileURLWithPath: path))
}

func read(_ path: String) throws -> Any { try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: path))) }

/// The largest footprint the engine process ever had.
func peak(_ pid: Int32?) -> Int {
    guard let pid else { return 0 }
    var info = rusage_info_v4()
    let status = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
    }
    return status == 0 ? Int(info.ri_lifetime_max_phys_footprint) : 0
}

func threadCPU() -> Double { Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)) / 1e9 }

// MARK: jobs

func runJob(_ job: [String: Any], engine: EsclopEngine) async -> [String: Any] {
    let id = job["id"] as! String, source = URL(fileURLWithPath: job["source"] as! String)
    var request = OptimisationRequest(sources: [source], origin: .cli, location: .path(job["output"] as! String))
    if let factor = job["compression"] as? Int { request.quality = CompressionQuality(tier: .custom, factor: factor) }
    if job["aggressive"] as? Bool == true { request.quality = .aggressive }
    if let format = job["format"] as? String { request.format = OutputFormat(name: format) }
    request.stripMetadata = job["strip"] as? Bool
    request.downscale = job["downscale"] as? Double
    request.targetBytes = job["under"] as? Int
    request.pdfDPI = job["dpi"] as? Int
    if let crop = job["crop"] as? [String: Any] {
        var rect: CropRect?
        if let r = crop["rect"] as? [Int] { rect = CropRect(x: r[0], y: r[1], width: r[2], height: r[3]) }
        request.crop = CropSize(
            width: crop["width"] as? Int, height: crop["height"] as? Int, longEdge: crop["longEdge"] as? Int,
            aspectRatio: crop["ratio"] as? String, smart: crop["smart"] as? Bool ?? false, rect: rect
        )
    }
    let start = ContinuousClock.now
    var record: [String: Any] = ["id": id]
    do {
        let result = try await engine.optimise(source, request: request) { _ in }
        record["output"] = result.output.path
        record["bytes"] = bytes(result.output)
        record["sha"] = sha(result.output)
        record["steps"] = result.steps
    } catch {
        record["error"] = "\(error)"
    }
    let spent = ContinuousClock.now - start
    record["ms"] = Double(spent.components.seconds) * 1000 + Double(spent.components.attoseconds) / 1e15
    record["enginePeak"] = peak(await EngineClient.shared.childProcessIdentifier)
    return record
}

func runJobs(_ jobs: [[String: Any]], atOnce: Int) async -> [[String: Any]] {
    let engine = EsclopEngine(settings: .shared)
    nonisolated(unsafe) let jobs = jobs
    nonisolated(unsafe) var records: [[String: Any]] = []
    await withTaskGroup(of: Data.self) { group in
        var next = 0
        func add() {
            guard next < jobs.count else { return }
            let index = next
            next += 1
            group.addTask { try! JSONSerialization.data(withJSONObject: await runJob(jobs[index], engine: engine)) }
        }
        for _ in 0 ..< atOnce { add() }
        for await data in group {
            records.append(try! JSONSerialization.jsonObject(with: data) as! [String: Any])
            add()
        }
    }
    return records
}

// MARK: the app, without its menu bar item

@MainActor func makeModel() -> AppModel {
    let settings = SettingsStore.shared
    let model = AppModel(settings: settings, service: AppModel.makeService(settings: settings), pasteboard: .withUniqueName()) { _ in }
    model.announce = { _ in }
    model.beep = {}
    return model
}

@MainActor func wait(_ seconds: Double, until condition: () -> Bool) async -> Bool {
    let end = ContinuousClock.now + .seconds(seconds)
    while !condition() {
        if ContinuousClock.now > end { return false }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return true
}

// MARK: watch

@MainActor func runWatch(_ spec: [String: Any]) async throws -> [String: Any] {
    let folder = URL(fileURLWithPath: spec["folder"] as! String, isDirectory: true)
    // accept.py passes `-location <folder>`: this process alone takes it for the place where
    // macOS saves screenshots. Without it the short way would never be tried.
    guard WatchPlan.canonical(OriginSignals.screenshotFolder()).path == WatchPlan.canonical(folder.path).path else {
        throw EsclopError.other("the screenshot folder is \(OriginSignals.screenshotFolder()), not the test's")
    }
    let settings = SettingsStore.shared
    try EsclopSettings.imageDirs.set([folder.path], in: settings)
    try EsclopSettings.videoDirs.set([], in: settings)
    try EsclopSettings.pdfDirs.set([], in: settings)
    try EsclopSettings.audioDirs.set([], in: settings)
    let model = makeModel()
    let folders = WatchedFolders(model: model, pipelines: { [] })
    folders.refresh()
    defer { folders.stop() }
    try await Task.sleep(for: .seconds(1))
    guard folders.watchedCount == 1 else { throw EsclopError.other("the folder is not watched") }

    // Something of our own to photograph: never the screen, which may show anything.
    let window = NSWindow(contentRect: NSRect(x: 80, y: 80, width: 900, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    let picture = NSImageView(frame: window.contentLayoutRect)
    if let path = spec["picture"] as? String { picture.image = NSImage(contentsOfFile: path) }
    window.contentView = picture

    let store = BackupStore(root: EsclopLocations.current().backups)
    var out: [[String: Any]] = []
    for scenario in spec["scenarios"] as! [[String: Any]] {
        var landed: [String: Date] = [:], sizes: [String: Int] = [:], firstChange: [String: Double] = [:]
        var events: [String] = []
        let start = Date()
        for step in scenario["steps"] as! [[String: Any]] {
            let at = step["at"] as! Double, name = step["name"] as! String
            let target = folder.appendingPathComponent(name)
            while Date().timeIntervalSince(start) < at {
                watchSizes()
                try await Task.sleep(for: .milliseconds(4))
            }
            switch step["op"] as! String {
            case "shoot", "replace":
                // As macOS saves one: whole under a hidden name, then renamed.
                let hidden = folder.appendingPathComponent(".\(name)-\(UUID().uuidString.prefix(4))")
                try Data(contentsOf: URL(fileURLWithPath: step["src"] as! String)).write(to: hidden)
                guard rename(hidden.path, target.path) == 0 else { throw EsclopError.other("rename failed") }
            case "edit":
                // As Preview saves an edit: a new file swapped in for the old one.
                let aside = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: target, create: true)
                let fresh = aside.appendingPathComponent(name)
                try Data(contentsOf: URL(fileURLWithPath: step["src"] as! String)).write(to: fresh)
                _ = try FileManager.default.replaceItemAt(target, withItemAt: fresh)
                try? FileManager.default.removeItem(at: aside)
            case "slow":
                // A slow writer: the final name from the start, twenty parts.
                let data = try Data(contentsOf: URL(fileURLWithPath: step["src"] as! String))
                FileManager.default.createFile(atPath: target.path, contents: nil)
                let handle = try FileHandle(forWritingTo: target)
                let part = data.count / 20 + 1
                for offset in stride(from: 0, to: data.count, by: part) {
                    try handle.write(contentsOf: data[offset ..< min(data.count, offset + part)])
                    try await Task.sleep(for: .milliseconds(60))
                }
                try handle.close()
            case "capture":
                window.orderFrontRegardless()
                try await Task.sleep(for: .milliseconds(300))
                let shot = Process()
                shot.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                shot.arguments = ["-x", "-o", "-l\(window.windowNumber)", target.path]
                try shot.run()
                while shot.isRunning { try await Task.sleep(for: .milliseconds(5)) }
                if shot.terminationStatus != 0 || bytes(target) <= 0 { events.append("screencapture failed (\(shot.terminationStatus))") }
                window.orderOut(nil)
            default: throw EsclopError.other("unknown step")
            }
            landed[name] = Date()
            sizes[name] = bytes(target)
            firstChange[name] = nil
        }
        func watchSizes() {
            for (name, size) in sizes where firstChange[name] == nil {
                let now = bytes(folder.appendingPathComponent(name))
                if now != size, now > 0 { firstChange[name] = Date().timeIntervalSince(landed[name]!) * 1000 }
            }
        }
        // Quiet means nothing at work for 5 s: past the burst, the checks and the 3 s hold.
        var quietSince = Date()
        while Date().timeIntervalSince(quietSince) < (scenario["quiet"] as? Double ?? 5) {
            watchSizes()
            if model.activeFiles > 0 { quietSince = Date() }
            if Date().timeIntervalSince(start) > 90 { events.append("still at work after 90 s"); break }
            try await Task.sleep(for: .milliseconds(4))
        }
        var files: [[String: Any]] = []
        for name in Set((scenario["steps"] as! [[String: Any]]).map { $0["name"] as! String }).sorted() {
            let file = folder.appendingPathComponent(name)
            let results = model.recent.filter { $0.source.lastPathComponent == name }
            let kept = store.entries().filter { $0.original.lastPathComponent == name }
            var record: [String: Any] = [
                "name": name, "sha": sha(file) ?? "gone", "bytes": bytes(file), "jobs": results.count,
                "backups": kept.map { sha($0.backup) ?? "gone" },
            ]
            record["ms"] = firstChange[name]
            // Undo, as the person's Restore does it.
            if scenario["restore"] as? Bool == true, let result = results.first {
                _ = await model.restore(result)
                record["restored"] = sha(file) ?? "gone"
            }
            files.append(record)
        }
        let left = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        out.append(["name": scenario["name"]!, "files": files, "events": events, "strays": left.filter { $0.hasPrefix(".") && $0 != ".DS_Store" }])
        try await Task.sleep(for: .seconds(1.2))
    }
    return ["scenarios": out]
}

/// Real macOS screenshots (`screencapture`) of a window of our own, with a photo and some text.
@MainActor func takeShots(_ shots: [[String: Any]]) async throws -> [[String: Any]] {
    var out: [[String: Any]] = []
    for shot in shots {
        let size = NSSize(width: shot["width"] as! Int, height: shot["height"] as! Int)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let split = NSView(frame: NSRect(origin: .zero, size: size))
        let picture = NSImageView(frame: NSRect(x: size.width / 2, y: 0, width: size.width / 2, height: size.height))
        picture.image = NSImage(contentsOfFile: shot["picture"] as! String)
        picture.imageScaling = .scaleAxesIndependently
        let words = NSTextView(frame: NSRect(x: 0, y: 0, width: size.width / 2, height: size.height))
        words.string = String(repeating: "\(shot["id"]!). The quick brown fox jumps over the lazy dog, 0123456789. ", count: Int(size.width * size.height / 9000))
        split.addSubview(words)
        split.addSubview(picture)
        window.contentView = split
        window.orderFrontRegardless()
        try await Task.sleep(for: .milliseconds(400))
        let take = Process()
        take.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        take.arguments = ["-x", "-o", "-l\(window.windowNumber)", shot["output"] as! String]
        try take.run()
        while take.isRunning { try await Task.sleep(for: .milliseconds(10)) }
        out.append(["id": shot["id"]!, "status": Int(take.terminationStatus), "bytes": bytes(URL(fileURLWithPath: shot["output"] as! String))])
        window.close()
    }
    return out
}

// MARK: batch

/// What the window really shows, read off a picture of it.
@MainActor func wordsShown(_ window: NSWindow, savingTo path: String?) async -> String {
    guard let view = window.contentView, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return "" }
    view.cacheDisplay(in: view.bounds, to: rep)
    if let path { try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path)) }
    guard let image = rep.cgImage else { return "" }
    // The header alone: the top 110 points. Read elsewhere, so that the main thread is the app's.
    let share = min(1, 110 / view.bounds.height)
    return await Task.detached { recognise(image, share: share) }.value
}

func recognise(_ image: CGImage, share: Double) -> String {
    let request = VNRecognizeTextRequest()
    request.recognitionLevel = .accurate
    request.usesLanguageCorrection = false
    request.regionOfInterest = CGRect(x: 0, y: 1 - share, width: 1, height: share)
    try? VNImageRequestHandler(cgImage: image).perform([request])
    return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: " | ")
}

/// The batch window: its controller keeps it to itself in the older version.
@MainActor func batchWindow() -> NSWindow? { NSApp.windows.first { $0.frameAutosaveName == "dev.esclop.batch" } }

@MainActor func runBatch(_ spec: [String: Any]) async throws -> [String: Any] {
    let files = (spec["files"] as! [String]).map { URL(fileURLWithPath: $0) }
    let repairs = spec["repairs"] as? [String: String] ?? [:]
    let settings = SettingsStore.shared
    try EsclopSettings.batchWindowFrom.set(2, in: settings)
    let model = makeModel()
    let controller = BatchWindowController(model: model)
    model.onBatch = { controller.show($0) }
    var out: [String: Any] = [:], checks: [[String: Any]] = []
    let before = Dictionary(uniqueKeysWithValues: files.map { ($0, (size: bytes($0), sha: sha($0) ?? "")) })

    /// The figures against the rows and, once nothing runs, against the disk.
    func check(_ moment: String, _ batch: Batch, settled: Bool) async {
        if settled { _ = await wait(3) { !batch.isRunning } ; try? await Task.sleep(for: .milliseconds(700)) }
        var done = 0, same = 0, failed = 0, restored = 0, cancelled = 0, going = 0, bytesBefore = 0, bytesAfter = 0, onDisk = 0
        for row in batch.rows {
            let original = before[row.source]?.size ?? row.bytesBefore
            switch row.state {
            case let .done(result): done += 1; bytesBefore += original; bytesAfter += bytes(result.output); onDisk += result.bytesAfter
            case .unchanged: same += 1; bytesBefore += original; bytesAfter += bytes(row.source); onDisk += original
            // A file repaired during the test is larger than when its row was made.
            case .restored: restored += 1; bytesBefore += original; bytesAfter += repairs[row.source.path] == nil ? bytes(row.source) : original; onDisk += original
            case .failed: failed += 1
            case .cancelled: cancelled += 1
            default: going += 1
            }
        }
        let expected = BatchPresentation(batch: batch)
        var record: [String: Any] = [
            "moment": moment, "rows": batch.rows.count, "done": done, "unchanged": same, "failed": failed, "restored": restored,
            "cancelled": cancelled, "running": going, "diskBefore": bytesBefore, "diskAfter": bytesAfter, "rowsAfter": onDisk,
            "batchBefore": batch.bytesBefore, "batchAfter": batch.bytesAfter, "title": expected.title, "counts": expected.counts,
        ]
        if settled, let window = batchWindow(), window.contentView != nil {
            record["seen"] = await wordsShown(window, savingTo: (spec["pictures"] as? String).map { "\($0)-\(moment).png" })
        }
        #if HAS_FIGURES
        if let figures = (batchWindow()?.contentView as? NSHostingView<BatchView>)?.rootView.figures {
            record["figuresCurrent"] = figures.shown == BatchFigures.Shown(batch)
        }
        #endif
        checks.append(record)
    }

    let start = ContinuousClock.now, cpu = threadCPU()
    func since(_ t: ContinuousClock.Instant) -> Double {
        let d = ContinuousClock.now - t
        return Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18
    }
    // How late the main thread answers while the batch runs.
    var worst = 0.0, beating = true
    let beat = Task { @MainActor in
        while beating {
            let asked = ContinuousClock.now
            try? await Task.sleep(for: .milliseconds(10))
            worst = max(worst, since(asked) - 0.01)
        }
    }
    model.optimise(files, origin: .dropZone)
    if files.count == 1 {
        out["finished"] = await wait(120) { model.activeFiles == 0 && model.recent.count == 1 }
        out["bytes"] = bytes(files[0])
        out["seconds"] = since(start)
        out["windowOpened"] = batchWindow() != nil
        return out
    }
    guard let batch = model.batch else { throw EsclopError.other("no batch opened") }
    let limit = spec["limit"] as? Double ?? 600
    if spec["plain"] as? Bool != true {
        _ = await wait(limit) { batch.finished >= files.count / 10 }
        batch.pause()
        // Files already at work finish; then nothing may move.
        _ = await wait(60) { !batch.rows.contains { if case .working = $0.state { return true } else { return false } } }
        try await Task.sleep(for: .milliseconds(500))
        let held = batch.finished
        try await Task.sleep(for: .seconds(1.5))
        out["heldWhilePaused"] = batch.finished == held
        await check("paused", batch, settled: false)
        if let window = batchWindow() { out["seenPaused"] = await wordsShown(window, savingTo: nil) }
        out["titlePaused"] = BatchPresentation(batch: batch).title
        batch.resume()
        _ = await wait(limit) { batch.finished >= files.count * 3 / 10 }
        batchWindow()?.close()
        let atClose = batch.finished
        _ = await wait(limit) { batch.finished >= min(files.count, atClose + files.count / 5) }
        out["wentOnWhileClosed"] = batch.finished > atClose
        model.showBatch()
        await check("reopened", batch, settled: false)
    }
    out["finished"] = await wait(limit) { !batch.isRunning }
    out["seconds"] = since(start)
    out["mainCPU"] = threadCPU() - cpu
    out["worstStall"] = worst
    await check("end", batch, settled: true)
    if spec["plain"] as? Bool != true {
        if !repairs.isEmpty {
            for (broken, good) in repairs {
                try FileManager.default.removeItem(atPath: broken)
                try FileManager.default.copyItem(atPath: good, toPath: broken)
            }
            model.retryFailed(batch)
            _ = await wait(limit) { !batch.isRunning }
            await check("retried", batch, settled: true)
        }
        await model.restoreAll(batch)
        await check("restored", batch, settled: true)
        out["notRestored"] = files.filter { url in
            let want = repairs[url.path].flatMap { sha(URL(fileURLWithPath: $0)) } ?? before[url]!.sha
            return sha(url) != want
        }.map(\.lastPathComponent)
        out["restoreErrors"] = batch.rows.compactMap(\.restoreError)
    }
    out["failures"] = Array(Set(batch.rows.compactMap { row -> String? in if case let .failed(why) = row.state { return row.source.lastPathComponent + ": " + why } else { return nil } })).sorted()
    beating = false
    await beat.value
    controller.close()
    out["checks"] = checks
    return out
}

// MARK: main

@main enum Probe {
    @MainActor static func main() {
        let environment = ProcessInfo.processInfo.environment, arguments = CommandLine.arguments
        guard environment["ESCLOP_SUPPORT_DIR"]?.isEmpty == false, environment["ESCLOP_BIN"]?.isEmpty == false, arguments.count >= 4 else {
            fputs("probe: needs ESCLOP_SUPPORT_DIR, ESCLOP_BIN and <mode> <in.json> <out.json>\n", stderr)
            exit(2)
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        Task { @MainActor in
            do {
                let input = try read(arguments[2])
                switch arguments[1] {
                case "jobs":
                    let atOnce = arguments.count > 4 ? Int(arguments[4]) ?? 1 : 1
                    try write(await runJobs(input as! [[String: Any]], atOnce: atOnce), to: arguments[3])
                case "watch": try write(try await runWatch(input as! [String: Any]), to: arguments[3])
                case "shots": try write(try await takeShots(input as! [[String: Any]]), to: arguments[3])
                case "batch": try write(try await runBatch(input as! [String: Any]), to: arguments[3])
                default: throw EsclopError.other("unknown mode \(arguments[1])")
                }
                exit(0)
            } catch {
                fputs("probe: \(error)\n", stderr)
                exit(1)
            }
        }
        app.run()
    }
}
