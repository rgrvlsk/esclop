// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Testing
@testable import EsclopCore

func scratchFolder(_ name: String = #function) throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("esclop-tests", isDirectory: true)
        .appendingPathComponent("\(name.filter(\.isLetter))-\(UUID().uuidString.prefix(8))", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

@Suite struct ToolLocatorTests {
    @Test func esclopBinComesFirst() throws {
        let folder = try scratchFolder()
        let fake = folder.appendingPathComponent("gifsicle")
        try "#!/bin/sh\necho fake\n".write(to: fake, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)
        let locator = ToolLocator(environment: ["ESCLOP_BIN": folder.path, "PATH": "/usr/bin:/bin"])
        #expect(locator.locate(.gifsicle) == fake)
        #expect(locator.searchDirectories.first == folder)
    }

    @Test func installedCommandLineFindsItsLibexec() throws {
        let prefix = try scratchFolder()
        let bin = prefix.appendingPathComponent("bin", isDirectory: true)
        let elsewhere = prefix.appendingPathComponent("elsewhere", isDirectory: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        let executable = bin.appendingPathComponent("esclop")
        try Data().write(to: executable)
        let link = elsewhere.appendingPathComponent("esclop")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: executable)
        let expected = prefix.appendingPathComponent("libexec/esclop", isDirectory: true).resolvingSymlinksInPath().path
        #expect(ToolLocator.libexecDirectory(forExecutable: executable).path == expected)
        #expect(ToolLocator.libexecDirectory(forExecutable: link).path == expected)
    }

    @Test func missingToolsSayWhich() {
        let locator = ToolLocator(searchDirectories: [], pathDirectories: [])
        #expect(throws: EsclopError.toolMissing("ffmpeg")) { try locator.url(for: .ffmpeg) }
        #expect(throws: EsclopError.toolMissing("esclop-engine")) { try locator.url(for: .esclopEngine) }
    }

    @Test func toolSetIsTheBundledOne() {
        #expect(Set(Tool.allCases.map(\.rawValue)) == ["esclop-engine", "ffmpeg", "ffprobe", "gifsicle"])
    }
}

@Suite struct ProcessRunnerTests {
    /// A stuck ffmpeg keeps printing its progress block with the same time in it.
    @Test(.timeLimit(.minutes(1))) func aChildThatStopsProgressingIsStopped() async throws {
        let progress = LockedArray()
        await #expect(throws: EsclopError.self) {
            try await ProcessRunner.run(
                executable: URL(fileURLWithPath: "/bin/sh"),
                arguments: ["-c", "i=0; while [ $i -lt 5 ]; do echo out_time_us=$i; i=$((i+1)); sleep 0.1; done; while :; do echo out_time_us=5; sleep 0.1; done"],
                options: ProcessOptions(stallTimeout: 1, madeProgress: { line in
                    guard line != progress.values.last else { return false }
                    progress.append(line)
                    return true
                })
            )
        }
        #expect(progress.values.count == 6)
    }

    @Test func capturesOutputAndLines() async throws {
        let lines = LockedArray()
        let result = try await ProcessRunner.run(
            executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", "printf 'a=1\\nb=2\\n'; echo oops >&2"],
            options: ProcessOptions(onStdoutLine: { lines.append($0) })
        )
        #expect(result.exitCode == 0)
        #expect(result.stdoutString == "a=1\nb=2\n")
        #expect(result.stderrString.contains("oops"))
        #expect(lines.values == ["a=1", "b=2"])
    }

    @Test func failureCarriesStderr() async throws {
        await #expect(throws: EsclopError.toolFailed(tool: "sh", exitCode: 3, stderr: "broken")) {
            try await ProcessRunner.run(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", "echo broken >&2; exit 3"])
        }
    }

    @Test func acceptedExitCodes() async throws {
        let result = try await ProcessRunner.run(
            executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", "exit 99"],
            options: ProcessOptions(acceptedExitCodes: [0, 99])
        )
        #expect(result.exitCode == 99)
    }

    @Test func feedsStdin() async throws {
        let result = try await ProcessRunner.run(
            executable: URL(fileURLWithPath: "/bin/cat"), arguments: [], options: ProcessOptions(stdin: Data("hello".utf8))
        )
        #expect(result.stdoutString == "hello")
    }

    /// Twenty timeouts, cancellations and quick runs at once, next to a long-lived child (a slow
    /// compile in CI), must all finish in bounded time: none of them may wait for another.
    @Test(.timeLimit(.minutes(1))) func concurrentTimeoutsAndCancelsDoNotWaitForEachOther() async throws {
        let sleep = URL(fileURLWithPath: "/bin/sleep")
        let slow = Task { try await ProcessRunner.run(executable: sleep, arguments: ["20"]) }
        defer { slow.cancel() }
        try await Task.sleep(nanoseconds: 100_000_000)
        let started = Date()
        try await withThrowingTaskGroup(of: String.self) { group in
            for index in 0 ..< 20 {
                group.addTask {
                    switch index % 3 {
                    case 0:
                        do {
                            try await ProcessRunner.run(executable: sleep, arguments: ["30"], options: ProcessOptions(timeout: 0.5))
                            return "timeout \(index): finished instead of timing out"
                        } catch let EsclopError.toolFailed(_, _, stderr) where stderr.contains("timed out after 0.5 s") {
                            return "ok"
                        }
                    case 1:
                        let task = Task { try await ProcessRunner.run(executable: sleep, arguments: ["30"]) }
                        try await Task.sleep(nanoseconds: 200_000_000)
                        task.cancel()
                        do {
                            _ = try await task.value
                            return "cancel \(index): finished instead of cancelling"
                        } catch EsclopError.cancelled {
                            return "ok"
                        }
                    default:
                        let result = try await ProcessRunner.run(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", "echo \(index)"])
                        return result.stdoutString == "\(index)\n" ? "ok" : "echo \(index): \(result.stdoutString)"
                    }
                }
            }
            for try await outcome in group {
                #expect(outcome == "ok")
            }
        }
        // Each child is killed within about half a second; leave a wide margin for loaded CI.
        let elapsed = Date().timeIntervalSince(started)
        #expect(elapsed < 15, "20 concurrent runs took \(elapsed) s")
    }

    /// A child that leaves a descendant behind (the way `xcrun` can) keeps its stdout open after
    /// it exits. The call must still end soon after the child does, and a timeout must still be one.
    @Test(.timeLimit(.minutes(1))) func descendantsHoldingThePipesDoNotHangTheCall() async throws {
        let sh = URL(fileURLWithPath: "/bin/sh")
        var started = Date()
        let result = try await ProcessRunner.run(executable: sh, arguments: ["-c", "sleep 30 & echo hi"])
        #expect(result.stdoutString == "hi\n")
        #expect(Date().timeIntervalSince(started) < 10)

        started = Date()
        do {
            try await ProcessRunner.run(executable: sh, arguments: ["-c", "sleep 30 & sleep 30"], options: ProcessOptions(timeout: 0.5))
            Issue.record("should have timed out")
        } catch let EsclopError.toolFailed(_, _, stderr) {
            #expect(stderr.contains("timed out"))
        }
        #expect(Date().timeIntervalSince(started) < 10)

        started = Date()
        let task = Task { try await ProcessRunner.run(executable: sh, arguments: ["-c", "sleep 30 & sleep 30"]) }
        try await Task.sleep(nanoseconds: 300_000_000)
        task.cancel()
        await #expect(throws: EsclopError.cancelled) { try await task.value }
        #expect(Date().timeIntervalSince(started) < 10)
    }

    /// CI's three cooperative threads were busy with CPU-bound tests; anything queued on
    /// `DispatchQueue.global()` (a timeout, a completion) waited until they finished. A timeout
    /// has to fire on time while the pool is busy, not after the child has already exited.
    /// The pool is kept busy for under a second: every test in the process shares it.
    @Test(.timeLimit(.minutes(1))) func timeoutsFireWhileTheCooperativePoolIsBusy() async throws {
        let run = Task {
            try await ProcessRunner.run(executable: URL(fileURLWithPath: "/bin/sleep"), arguments: ["0.5"], options: ProcessOptions(timeout: 0.1))
        }
        try await Task.sleep(nanoseconds: 30_000_000) // launched, timeout armed
        let spinUntil = Date().addingTimeInterval(0.8)
        let spinners = (0 ..< ProcessInfo.processInfo.activeProcessorCount).map { _ in
            Task.detached { while Date() < spinUntil {} }
        }
        defer { spinners.forEach { $0.cancel() } }
        do {
            _ = try await run.value
            Issue.record("the 0.1 s timeout fired only after the 0.5 s child had finished")
        } catch let EsclopError.toolFailed(_, _, stderr) {
            #expect(stderr.contains("timed out"))
        }
    }

    /// The structural half of the test above, which cannot saturate the pool for long: nothing
    /// in the runner may schedule on the global queues.
    @Test func runnerNeverSchedulesOnTheGlobalQueue() throws {
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Sources/EsclopCore/ProcessRunner.swift").standardizedFileURL
        let code = try String(contentsOf: source, encoding: .utf8)
            .split(separator: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
        let offending = code.filter { $0.contains("DispatchQueue.global") }
        #expect(offending.isEmpty, "\(offending)")
    }

    @Test func longRunningChildStreamsLines() async throws {
        let child = try ProcessRunner.launch(executable: URL(fileURLWithPath: "/bin/cat"), arguments: [])
        try child.send("one")
        try child.send("two")
        var received: [String] = []
        for await line in child.lines {
            received.append(line)
            if received.count == 2 { break }
        }
        #expect(received == ["one", "two"])
        child.stop(grace: 0.1)
    }

    @Test func setsEsclopBin() async throws {
        let folder = try scratchFolder()
        let locator = ToolLocator(searchDirectories: [folder])
        let result = try await ProcessRunner.run(
            executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", "printf %s \"$ESCLOP_BIN\""], locator: locator
        )
        #expect(result.stdoutString == folder.path)
    }
}

/// Stress judges for ProcessRunner. They saturate the CPUs for several seconds, which makes
/// the wall-clock assertions of other suites in the same test process flaky on a 5-CPU CI
/// runner, so they run on their own: `ESCLOP_STRESS=1 Scripts/test.sh --filter ProcessRunnerStressTests`.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["ESCLOP_STRESS"] != nil, "set ESCLOP_STRESS=1"))
struct ProcessRunnerStressTests {
    /// The stress judge for pipe draining: many children at once, each interleaving megabytes on
    /// stdout and stderr (more than a pipe buffer holds, so a reader that stalls blocks the child),
    /// some fed megabytes on stdin while they write, with line handlers on both streams.
    @Test(.timeLimit(.minutes(1))) func manyChildrenWritingMegabytesToBothPipesAllFinish() async throws {
        let perl = URL(fileURLWithPath: "/usr/bin/perl")
        let chunk = 64 * 1024
        let chunks = 48 // 3 MB per stream
        let writer = "for (1..\(chunks)) { print STDOUT 'o' x \(chunk - 1), qq(\\n); print STDERR 'e' x \(chunk - 1), qq(\\n) }"
        let echo = "binmode STDIN; my $n = 0; while (read(STDIN, my $b, 65536)) { $n += length $b; print STDERR 'e' x 65535, qq(\\n) } print $n"
        let input = Data(repeating: 0x69, count: 2 * 1024 * 1024)
        for _ in 0 ..< 3 {
            try await withThrowingTaskGroup(of: Void.self) { group in
                for index in 0 ..< 24 {
                    group.addTask {
                        let lines = LockedArray()
                        if index % 3 == 2 {
                            let result = try await ProcessRunner.run(
                                executable: perl, arguments: ["-e", echo],
                                options: ProcessOptions(timeout: 45, stdin: input, onStderrLine: { _ in lines.append("") })
                            )
                            #expect(result.stdoutString == "\(input.count)")
                            #expect(result.stderr.count <= 64 * 1024)
                        } else {
                            let result = try await ProcessRunner.run(
                                executable: perl, arguments: ["-e", writer],
                                options: ProcessOptions(timeout: 45, onStdoutLine: { _ in lines.append("") }, onStderrLine: { _ in lines.append("") })
                            )
                            #expect(result.stdout.count == chunk * chunks)
                            #expect(result.stderr.count == 64 * 1024)
                            #expect(lines.values.count == 2 * chunks)
                        }
                    }
                }
                try await group.waitForAll()
            }
        }
    }

    /// A long-lived child's last words on stderr (a crash message) must be in `stderrTail` by
    /// the time `onExit` runs, or the error that reports the crash loses them.
    @Test(.timeLimit(.minutes(1))) func exitHandlersSeeTheLastStderr() async throws {
        let sh = URL(fileURLWithPath: "/bin/sh")
        try await withThrowingTaskGroup(of: String.self) { group in
            for index in 0 ..< 200 {
                group.addTask {
                    let child = try ProcessRunner.launch(executable: sh, arguments: ["-c", "echo dying-\(index) >&2; exit 3"])
                    return await withCheckedContinuation { continuation in
                        child.onExit { _ in continuation.resume(returning: child.stderrTail) }
                    }
                }
            }
            var missing = 0
            for try await tail in group where !tail.contains("dying-") { missing += 1 }
            #expect(missing == 0, "\(missing) of 200 exit handlers ran before the child's stderr arrived")
        }
    }
}

final class LockedArray: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []
    func append(_ value: String) { lock.lock(); storage.append(value); lock.unlock() }
    var values: [String] { lock.lock(); defer { lock.unlock() }; return storage }
}

@Suite struct BackupTests {
    @Test(arguments: ["photo.webp", "photo.png"])
    func anOldResultCannotRestoreADifferentFilesBackup(intermediateName: String) throws {
        let folder = try scratchFolder()
        var store = BackupStore(root: folder.appendingPathComponent("backups"))
        let source = folder.appendingPathComponent("photo.png")
        let output = folder.appendingPathComponent(intermediateName)
        try Data("PNG".utf8).write(to: source)
        try Data((output == source ? "crop1" : "img").utf8).write(to: output)
        let intermediate = try store.backUp(output)
        try Data("crop".utf8).write(to: output)
        let old = OptimisationResult(source: source, output: output, backup: intermediate.backup, kind: .image,
                                     bytesBefore: 3, bytesAfter: 4, startedAt: Date(), finishedAt: Date())
        store.trash = { _ in
            Issue.record("A mismatched backup must be refused before touching either file")
            throw CocoaError(.fileWriteNoPermission)
        }
        #expect(throws: EsclopError.self) { try store.restore(old) }
        if source != output { #expect(try Data(contentsOf: source) == Data("PNG".utf8)) }
        #expect(try Data(contentsOf: output) == Data("crop".utf8))
    }

    @Test func backUpRestoreAndPrune() throws {
        let folder = try scratchFolder()
        var store = BackupStore(root: folder.appendingPathComponent("backups"))
        let original = folder.appendingPathComponent("photo.png")
        try Data("original".utf8).write(to: original)

        let entry = try store.backUp(original, requestID: UUID())
        #expect(FileManager.default.fileExists(atPath: entry.backup.path))
        #expect(FileManager.default.fileExists(atPath: entry.backup.deletingLastPathComponent().appendingPathComponent("manifest.json").path))
        #expect(store.entries().map(\.id) == [entry.id])
        #expect(store.entry(forBackup: entry.backup)?.id == entry.id)
        #expect(entry.bytes == 8)

        // Converted output replaced the original; restore brings the PNG back and removes the JPEG.
        let output = folder.appendingPathComponent("photo.jpeg")
        try Data("optimised".utf8).write(to: output)
        try FileManager.default.removeItem(at: original)
        let updated = try store.setOutput(output, for: entry)
        #expect(store.latest(for: output)?.id == entry.id)
        let trash = try scratchFolder()
        store.trash = { url in
            let moved = trash.appendingPathComponent(url.lastPathComponent)
            try FileManager.default.moveItem(at: url, to: moved)
            return moved
        }
        let result = OptimisationResult(
            source: original, output: output, backup: updated.backup, kind: .image,
            bytesBefore: 8, bytesAfter: 9, startedAt: Date(), finishedAt: Date()
        )
        let report = try store.restore(result)
        #expect(try String(contentsOf: original, encoding: .utf8) == "original")
        #expect(!FileManager.default.fileExists(atPath: output.path))
        #expect(report.trashed == [trash.appendingPathComponent("photo.jpeg")], "the converted copy goes to the Trash")

        #expect(store.prune(olderThan: 7) == 0)
        #expect(store.prune(olderThan: 1, now: Date().addingTimeInterval(3 * 86400)) == 1)
        #expect(store.entries().isEmpty)
    }

    /// The Trash refuses: nothing is deleted for good. A converted copy stays where it is, and an
    /// edited file at the source path stops the restore.
    @Test func whenTheTrashRefusesNothingIsDeleted() throws {
        let folder = try scratchFolder()
        var store = BackupStore(root: folder.appendingPathComponent("backups"))
        store.trash = { _ in throw CocoaError(.fileWriteNoPermission) }
        let original = folder.appendingPathComponent("photo.png")
        try Data("original".utf8).write(to: original)
        let entry = try store.backUp(original)
        let output = folder.appendingPathComponent("photo.jpeg")
        try Data("optimised".utf8).write(to: output)
        try FileManager.default.removeItem(at: original)
        let converted = OptimisationResult(source: original, output: output, backup: entry.backup, kind: .image, bytesBefore: 8, bytesAfter: 9, startedAt: Date(), finishedAt: Date())
        let report = try store.restore(converted)
        #expect(try String(contentsOf: original, encoding: .utf8) == "original")
        #expect(report.leftInPlace == output)
        #expect(try String(contentsOf: output, encoding: .utf8) == "optimised", "still there")

        try Data("edited later".utf8).write(to: original)
        let inPlace = OptimisationResult(source: original, output: original, backup: entry.backup, kind: .image, bytesBefore: 8, bytesAfter: 9, startedAt: Date(), finishedAt: Date())
        #expect(throws: EsclopError.self) { try store.restore(inPlace) }
        #expect(try String(contentsOf: original, encoding: .utf8) == "edited later", "the edit is kept")
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.contains("esclop-restore") }.isEmpty)
    }

    /// Y1: an original already back (here by an earlier restore, as `esclop restore` would from
    /// another process) is not put back again: that sent the original itself to the Trash.
    @Test(arguments: ["photo.png", "PHOTO.png"])
    func anOriginalBackInPlaceIsNotPutBackAgain(outputName: String) throws {
        let folder = try scratchFolder()
        var store = BackupStore(root: folder.appendingPathComponent("backups"))
        let trash = try scratchFolder()
        store.trash = { url in
            let moved = trash.appendingPathComponent(UUID().uuidString)
            try FileManager.default.moveItem(at: url, to: moved)
            return moved
        }
        let file = folder.appendingPathComponent("photo.png")
        try Data("original".utf8).write(to: file)
        let entry = try store.backUp(file)
        try Data("small".utf8).write(to: file)
        try store.setOutput(file, for: entry)
        let output = folder.appendingPathComponent(outputName)
        if !FileManager.default.fileExists(atPath: output.path) { // case-sensitive volume
            try FileManager.default.createSymbolicLink(at: output, withDestinationURL: file)
        }
        let result = OptimisationResult(source: file, output: output, backup: entry.backup, kind: .image, bytesBefore: 8, bytesAfter: 5, startedAt: Date(), finishedAt: Date())
        let first = try store.restore(result)
        #expect(first.trashed.isEmpty && first.leftInPlace == nil && !first.alreadyRestored && first.version == FileVersion(result.source))
        let again = try store.restore(result)
        #expect(again.alreadyRestored && again.trashed.isEmpty && again.version == first.version)
        #expect(try String(contentsOf: file, encoding: .utf8) == "original")
        #expect(try FileManager.default.contentsOfDirectory(atPath: trash.path).isEmpty, "nothing went to the Trash")
    }

    /// The manifest could not be written after the result was placed (a full disk): only the result
    /// itself says which version is ours, and without that whatever is there goes to the Trash.
    @Test(arguments: [true, false]) func aBackupThatWasNeverFinishedReplacesNoEdit(edited: Bool) throws {
        for remembers in [true, false] {
            let folder = try scratchFolder(), trash = try scratchFolder()
            var store = BackupStore(root: folder.appendingPathComponent("backups"))
            store.trash = { url in
                let moved = trash.appendingPathComponent(UUID().uuidString)
                try FileManager.default.moveItem(at: url, to: moved)
                return moved
            }
            let file = folder.appendingPathComponent("doc.pdf")
            try Data("original".utf8).write(to: file)
            let entry = try store.backUp(file)
            try Data("small".utf8).write(to: file, options: .atomic)
            var result = OptimisationResult(source: file, output: file, backup: entry.backup, kind: .pdf, bytesBefore: 8, bytesAfter: 5, startedAt: Date(), finishedAt: Date())
            if remembers { result.placed = FileVersion(file) }
            if edited { try Data("theirs".utf8.prefix(5)).write(to: file, options: .atomic) }
            #expect(try store.restore(result).trashed.count == (edited || !remembers ? 1 : 0))
            #expect(try String(contentsOf: file, encoding: .utf8) == "original")
        }
    }

    /// V2: a restore leaves a mark the watcher honours (the optimised mark is gone), until the
    /// file changes again.
    @Test func aRestoredOriginalIsMarkedUntilItChanges() throws {
        let folder = try scratchFolder()
        let store = BackupStore(root: folder.appendingPathComponent("backups"))
        let original = folder.appendingPathComponent("photo.png")
        try Data("original".utf8).write(to: original)
        let entry = try store.backUp(original)
        try Data("optimised".utf8).write(to: original)
        try store.setOutput(original, for: entry)
        try OptimisedMark.set(original)
        let finished = Date().addingTimeInterval(5)
        let result = OptimisationResult(source: original, output: original, backup: entry.backup, kind: .image, bytesBefore: 8, bytesAfter: 9, startedAt: Date(), finishedAt: finished)
        try store.restore(result)
        #expect(!OptimisedMark.isMarked(original))
        #expect(RestoredMark.holds(original))
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(60)], ofItemAtPath: original.path)
        #expect(!RestoredMark.holds(original), "changed since: a new file to the watcher")
    }

    @Test func optimisedMark() throws {
        let file = try scratchFolder().appendingPathComponent("a.txt")
        try Data("x".utf8).write(to: file)
        #expect(!OptimisedMark.isMarked(file))
        try OptimisedMark.set(file, note: "1")
        #expect(OptimisedMark.isMarked(file))
        #expect(OptimisedMark.value(file) == "1")
        #expect(Xattr.names(at: file).contains(OptimisedMark.name))
        OptimisedMark.clear(file)
        #expect(!OptimisedMark.isMarked(file))
    }
}

@Suite struct OutputLocationTests {
    /// A crash in the middle of a swap leaves a hidden staged file beside the target: it goes
    /// once a day old by its status change date, never while a swap may still use it, whatever
    /// old modification date it kept from its source.
    @Test func stagingLeftoversGoOnlyOnceADayOld() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("esclop-leftovers-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let staged = folder.appendingPathComponent(".photo.jpg.esclop-1A2B3C4D")
        let mine = folder.appendingPathComponent(".photo.jpg.mine")
        for file in [staged, mine] {
            try Data("x".utf8).write(to: file)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 0)], ofItemAtPath: file.path)
        }
        StagedFiles.removeLeftovers(in: folder)
        #expect(FileManager.default.fileExists(atPath: staged.path), "staged just now: a swap may be using it")
        StagedFiles.removeLeftovers(in: folder, now: Date().addingTimeInterval(2 * 86400))
        #expect(!FileManager.default.fileExists(atPath: staged.path))
        #expect(FileManager.default.fileExists(atPath: mine.path), "not L'Esclop's")
    }

    let source = URL(fileURLWithPath: "/Volumes/Media/Pictures/shot.png")

    @Test func inPlaceKeepsTheFolder() {
        #expect(OutputLocation.inPlace.destination(for: source, extension: "png").path == "/Volumes/Media/Pictures/shot.png")
        #expect(OutputLocation.inPlace.destination(for: source, extension: "jpeg").path == "/Volumes/Media/Pictures/shot.jpeg")
    }

    @Test func sameFolderNeverOverwrites() throws {
        let folder = try scratchFolder()
        let file = folder.appendingPathComponent("shot.png")
        try Data().write(to: file)
        let first = OutputLocation.sameFolder.destination(for: file, extension: "png")
        #expect(first.lastPathComponent == "shot-optimised.png")
        try Data().write(to: first)
        #expect(OutputLocation.sameFolder.destination(for: file, extension: "png").lastPathComponent == "shot-optimised 2.png")
        // "%f" with a new extension is just the new extension.
        #expect(OutputLocation.sameFolder.destination(for: file, extension: "webp", sameFolderTemplate: "%f").lastPathComponent == "shot.webp")
        #expect(OutputLocation.sameFolder.destination(for: file, extension: "png", sameFolderTemplate: "%f").lastPathComponent == "shot-optimised 2.png")
        // The default template names only same-format results; a conversion keeps the plain name.
        #expect(OutputLocation.sameFolder.destination(for: file, extension: "webp").lastPathComponent == "shot.webp")
        #expect(OutputLocation.sameFolder.destination(for: file, extension: "webp", sameFolderTemplate: "%f-small").lastPathComponent == "shot-small.webp")
    }

    @Test func templates() {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        #expect(OutputLocation.path("~/out/%f.%e").destination(for: source, extension: "webp").path == "\(home)/out/shot.webp")
        #expect(OutputLocation.path("~/out/").destination(for: source, extension: "webp").path == "\(home)/out/shot.webp")
        #expect(OutputLocation.path("%d/small/%f-1").destination(for: source, extension: "png").path == "/Volumes/Media/Pictures/small/shot-1.png")
        #expect(OutputLocation.path("converted/%f").destination(for: source, extension: "jpeg").path == "/Volumes/Media/Pictures/converted/shot.jpeg")
        let temp = OutputLocation.temporary.destination(for: source, extension: "png", temporaryRoot: URL(fileURLWithPath: "/tmp/esclop"))
        #expect(temp.path.hasPrefix("/tmp/esclop/results/"))
        #expect(temp.lastPathComponent == "shot.png")
    }

    @Test func cropSizes() {
        #expect(CropSize(aspectRatio: "16:9").aspectRatioValue == 16.0 / 9.0)
        #expect(CropSize(aspectRatio: "1.5").aspectRatioValue == 1.5)
        #expect(CropSize(aspectRatio: "bad").aspectRatioValue == nil)
        // Aspect crops keep as much as fits.
        #expect(CropSize(aspectRatio: "1:1").targetSize(fromWidth: 400, height: 300) == (300, 300))
        #expect(CropSize(longEdge: 160, aspectRatio: "16:9").targetSize(fromWidth: 1920, height: 1440) == (160, 90))
        #expect(CropSize(longEdge: 200).targetSize(fromWidth: 400, height: 300) == (200, 150))
        #expect(CropSize(longEdge: 800).targetSize(fromWidth: 400, height: 300) == (400, 300))
        #expect(CropSize(width: 100).targetSize(fromWidth: 400, height: 300) == (100, 75))
        #expect(CropSize(width: 100, height: 100).targetSize(fromWidth: 400, height: 300) == (100, 100))
        #expect(CropSize(width: 100, height: 100).cropsAspect(fromWidth: 400, height: 300))
        #expect(!CropSize(width: 200).cropsAspect(fromWidth: 400, height: 300))
    }
}

/// Every format L'Esclop writes reads back as its kind, also on a macOS with no type for it
/// (`.opus` on macOS 15 was "Unsupported file").
@Suite struct MediaKindTests {
    @Test func everyWrittenFormatReadsBackAsItsKind() {
        for format in OutputFormat.allCases where format != .gifVideo {
            #expect(MediaKind.of(URL(fileURLWithPath: "/x/a.\(format.fileExtension)")) == format.kind, "\(format.rawValue)")
        }
        #expect(MediaKind.of(URL(fileURLWithPath: "/x/a.ogg")) == .audio)
        #expect(MediaKind.of(URL(fileURLWithPath: "/x/README")) == nil)
        #expect(MediaKind.of(URL(fileURLWithPath: "/x/log.x265")) == nil, "a codec name is not a file L'Esclop writes")
    }
}
