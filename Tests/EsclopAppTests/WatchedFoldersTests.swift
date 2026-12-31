// SPDX-License-Identifier: GPL-3.0-or-later

import CoreServices
import EsclopCore
import EsclopIPC
import EsclopPipelines
@testable import EsclopAppKit
import Foundation
import Testing

/// What a new file in a watched folder gets, without a file system.
@MainActor
@Suite struct WatchPlanTests {
    let folder = URL(fileURLWithPath: "/watched")
    var targets: [WatchTarget] { [WatchTarget(folder: folder, kinds: [.image, .video])] }
    let limits: (MediaKind) -> (min: Int, max: Int) = { _ in (min: 1000, max: 10_000_000) }

    func decide(_ name: String, in targets: [WatchTarget]? = nil, size: Int = 100_000, marked: Bool = false, justWritten: Bool = false) -> WatchDecision {
        WatchPlan.decide(
            folder.appendingPathComponent(name), targets: targets ?? self.targets, size: size, isMarked: marked,
            justWritten: justWritten, limits: limits
        )
    }

    @Test func aNewScreenshotIsOptimised() {
        #expect(decide("Screenshot 2026-11-10 at 10.15.00.png") == .optimise(.image))
        #expect(decide("Screen Recording.mov") == .optimise(.video))
    }

    @Test func hiddenTemporaryAndPartialFilesAreLeftAlone() {
        for name in [".Screenshot.png", ".DS_Store", "~$draft.png", "photo.png.download", "clip.mov.crdownload", "a.png.part"] {
            #expect(decide(name) == .skip(.hidden), "\(name)")
        }
    }

    /// V2: an original a restore put back (the CLI's, an agent's) is not optimised again.
    @Test func aRestoredOriginalIsLeftAlone() {
        let file = folder.appendingPathComponent("photo.png")
        #expect(WatchPlan.decide(file, targets: targets, size: 100_000, isMarked: false, restored: true, justWritten: false, limits: limits) == .skip(.restored))
        #expect(WatchPlan.decide(file, targets: targets, size: 100_000, isMarked: false, restored: false, justWritten: false, limits: limits) == .optimise(.image))
    }

    @Test func onlyTheKindsTheListsAskFor() {
        #expect(decide("report.pdf") == .skip(.notWatched), "PDFs are not watched in this folder")
        #expect(decide("notes.txt") == .skip(.unsupported))
    }

    @Test func onlyFilesDirectlyInTheFolder() {
        #expect(WatchPlan.decide(
            folder.appendingPathComponent("exports/a.png"), targets: targets, size: 100_000, isMarked: false, justWritten: false, limits: limits
        ) == .skip(.notWatched))
    }

    @Test func optimisedOrJustWrittenFilesAreNotOptimisedAgain() {
        #expect(decide("a.png", marked: true) == .skip(.alreadyOptimised))
        #expect(decide("a.png", justWritten: true) == .skip(.justWritten))
    }

    @Test func sizeLimitsApplyToThePlainOptimisation() {
        #expect(decide("a.png", size: 0) == .skip(.empty))
        #expect(decide("a.png", size: 500) == .skip(.tooSmall))
        #expect(decide("a.png", size: 20_000_000) == .skip(.tooLarge))
    }

    /// G5: a folder's formats to skip and its ignore file leave files alone, pipelines' too.
    @Test func aFolderSkipsItsFormatsAndWhatItsIgnoreFileNames() {
        let ruled = [WatchTarget(folder: folder, kinds: [.image, .video], pipeline: "web", pipelineKinds: [.video], rules: FolderRules(folder: "/watched", skipFormats: ["GIF", ".heic"]))]
        #expect(decide("a.gif", in: ruled) == .skip(.skippedFormat))
        #expect(decide("a.HEIC", in: ruled) == .skip(.skippedFormat))
        #expect(decide("a.png", in: ruled) == .optimise(.image))
        let jpegs = [WatchTarget(folder: folder, kinds: [.image], rules: FolderRules(folder: "/watched", skipFormats: ["jpg"]))]
        #expect(decide("a.jpeg", in: jpegs) == .skip(.skippedFormat), "jpg names the type")
        #expect(WatchPlan.decide(folder.appendingPathComponent("a.mov"), targets: ruled, size: 100_000, isMarked: false, justWritten: false, ignored: true, limits: limits) == .skip(.ignored))
    }

    @Test func ignorePatternsWorkAsGitignoreDoes() {
        let patterns = ["# exports", "", "*.tmp.png", "draft-*", "!draft-final.png", "/Screen Recording*", "**/raw?.mov", "build/"]
        for name in ["a.tmp.png", "draft-1.png", "DRAFT-2.PNG", "Screen Recording 2026.mov", "raw1.mov"] {
            #expect(IgnoreFile.ignores(name, patterns: patterns), "\(name)")
        }
        for name in ["a.png", "draft-final.png", "raw12.mov", "build"] {
            #expect(!IgnoreFile.ignores(name, patterns: patterns), "\(name)")
        }
    }

    /// Clop 3.5's ignore files for one kind (`.clopignore-video`) and ours apply to that kind only.
    @Test func anIgnoreFileForOneKindAppliesToThatKind() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("esclop-ignore-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try "draft-*\n".write(to: folder.appendingPathComponent(".clopignore-video"), atomically: true, encoding: .utf8)
        try "raw-*\n".write(to: folder.appendingPathComponent(".esclopignore-image"), atomically: true, encoding: .utf8)
        try "!raw-keep.png\n".write(to: folder.appendingPathComponent(".clopignore-image"), atomically: true, encoding: .utf8)
        try "*.tmp.*\n".write(to: folder.appendingPathComponent(".clopignore"), atomically: true, encoding: .utf8)
        func ignored(_ name: String) -> Bool { WatchedFolders.isIgnored(folder.appendingPathComponent(name)) }
        #expect(ignored("draft-1.mov"))
        #expect(!ignored("draft-1.png"), "the video file leaves images alone")
        #expect(ignored("raw-1.png"))
        #expect(!ignored("raw-keep.png"), "Clop's file for the kind comes after ours")
        #expect(!ignored("raw-1.mov"))
        #expect(ignored("a.tmp.pdf"), "the plain file applies to every kind")
    }

    @Test func pixelLimitsUseTheLongerSide() {
        let rules = FolderRules(folder: "/watched", minPixels: 200, maxPixels: 4000)
        #expect(rules.skip(longerSide: 64) == .tooFewPixels)
        #expect(rules.skip(longerSide: 5000) == .tooManyPixels)
        #expect(rules.skip(longerSide: 1920) == nil)
        #expect(rules.skip(longerSide: nil) == nil, "an unknown size passes")
        #expect(FolderRules(folder: "/watched").skip(longerSide: 1) == nil)
    }

    /// The setting holds one JSON object per folder; an edit replaces that folder's entry, an
    /// emptied one goes, and the targets carry each folder's rules.
    @Test func rulesAreStoredPerFolder() throws {
        let settings = TestSettings()
        var list = FolderRules.replacing(FolderRules(folder: "~/Desktop", skipFormats: ["gif"]), in: ["not json"])
        list = FolderRules.replacing(FolderRules(folder: "/watched", minPixels: 100), in: list)
        list = FolderRules.replacing(FolderRules(folder: "~/Desktop", maxPixels: 900), in: list)
        #expect(list.count == 3 && list[0] == "not json")
        try EsclopSettings.watchedFolderRules.set(list, in: settings.store)
        #expect(FolderRules.all(in: settings.store) == [FolderRules(folder: "/watched", minPixels: 100), FolderRules(folder: "~/Desktop", maxPixels: 900)])
        #expect(FolderRules.replacing(FolderRules(folder: "/watched"), in: list).count == 2, "an empty entry goes")
        try EsclopSettings.imageDirs.set(["/watched"], in: settings.store)
        try EsclopSettings.enableAutomaticImageOptimisations.set(true, in: settings.store)
        let target = try #require(WatchPlan.targets(settings: settings.store, pipelines: []).first { $0.folder == WatchPlan.canonical("/watched") })
        #expect(target.rules?.minPixels == 100)
    }

    @Test func aPipelineRunsInsteadForTheKindsItHasStepsFor() {
        let target = WatchTarget(folder: folder, kinds: [.image, .video], pipeline: "web", pipelineKinds: [.image])
        #expect(decide("a.png", in: [target]) == .pipeline("web", .image))
        #expect(decide("a.png", in: [target], size: 500) == .pipeline("web", .image), "the pipeline decides what is too small")
        #expect(decide("a.mov", in: [target]) == .optimise(.video), "no video steps: the plain optimisation")
        #expect(decide("a.png", in: [target], marked: true) == .skip(.alreadyOptimised))
    }

    @Test func targetsComeFromTheListsAndThePipelineTriggers() throws {
        let settings = TestSettings()
        try EsclopSettings.imageDirs.set(["~/Desktop", "/tmp/shots"], in: settings.store)
        try EsclopSettings.videoDirs.set(["~/Desktop"], in: settings.store)
        try EsclopSettings.enableAutomaticPDFOptimisations.set(false, in: settings.store)
        try EsclopSettings.pdfDirs.set(["/tmp/papers"], in: settings.store)
        let images = PipelineSection(kind: .image, steps: [.optimise()])
        let pipelines = [
            Pipeline(name: "zeta", triggers: [.folder("/tmp/shots")], sections: [images]),
            Pipeline(name: "alpha", triggers: [.folder("/tmp/shots"), .clipboard], sections: [images]),
            Pipeline(name: "drop", triggers: [.folder("/tmp/drop")], sections: [PipelineSection(steps: [.optimise()])]),
        ]
        let targets = WatchPlan.targets(settings: settings.store, pipelines: pipelines)
        let desktop = WatchPlan.canonical("~/Desktop")
        #expect(targets.map(\.folder) == [desktop, WatchPlan.canonical("/tmp/shots"), WatchPlan.canonical("/tmp/drop")], "one entry per folder; PDFs are off")
        #expect(targets[0].kinds == [.image, .video] && targets[0].pipeline == nil)
        #expect(targets[1].pipeline == "alpha", "the first pipeline by name wins a folder")
        #expect(targets[1].pipelineKinds == [.image])
        #expect(targets[2].kinds.isEmpty && targets[2].pipelineKinds == Set(MediaKind.allCases), "an any-file pipeline watches its folder for every kind")
    }

    @Test func aBurstLargerThanTheCountIsTooLarge() throws {
        let settings = TestSettings()
        #expect(WatchPlan.countLimit(.image, settings: settings.store) == 4, "Clop's counts")
        #expect(WatchPlan.countLimit(.video, settings: settings.store) == 1)
        #expect(WatchPlan.countLimit(.pdf, settings: settings.store) == 2)
        #expect(WatchPlan.countLimit(.audio, settings: settings.store) == 2)
        let files = (1 ... 5).map { URL(fileURLWithPath: "/w/\($0).png") }
        #expect(Burst(kind: .image, files: Array(files.prefix(4)), limit: 4).isTooLarge == false)
        #expect(Burst(kind: .image, files: files, limit: 4).isTooLarge)
    }

    @Test func aFolderThatIsNotThereIsMissing() {
        let temp = TempDir()
        #expect(FolderStatus.check(temp.url) == .watching)
        #expect(FolderStatus.check(temp.url.appendingPathComponent("gone")) == .missing)
        #expect(FolderStatus.check(temp.file("a.png")) == .missing, "a file is not a folder")
    }

    @Test func aFolderTheAppCannotReadSaysSo() throws {
        let temp = TempDir()
        let locked = temp.url.appendingPathComponent("locked", isDirectory: true)
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path) }
        #expect(FolderStatus.check(locked) == .unreadable)
        #expect(FolderRow.problem(.unreadable)?.contains("Files & Folders") == true)
        #expect(FolderRow.problem(.missing) != nil)
        #expect(FolderRow.problem(.watching) == nil)
    }
}

/// Waiting for a file that is still being written.
@Suite struct FileSettleTests {
    /// A writer appends for a second; the wait ends only after it stopped.
    @Test func aFileStillBeingWrittenWaits() async throws {
        let temp = TempDir()
        let file = temp.file("recording.mov", bytes: 1000)
        let finished = Flag()
        let writer = Task.detached {
            let handle = try FileHandle(forWritingTo: file)
            for _ in 0 ..< 20 {
                try handle.seekToEnd()
                try handle.write(contentsOf: Data(repeating: 0x41, count: 1000))
                try await Task.sleep(for: .milliseconds(50))
            }
            try handle.close()
            finished.set()
        }
        let settled = await FileSettle.wait(for: file, interval: .milliseconds(150))
        #expect(settled == .steady)
        #expect(finished.isSet, "the wait ended only once the writer stopped")
        #expect(FileSettle.snapshot(file)?.size == 21000)
        try await writer.value
    }

    /// A network copy that stalls for 0.7 s between writes is not taken for a finished file.
    @Test func aCopyThatStallsIsStillWaitedFor() async throws {
        let temp = TempDir()
        let file = temp.file("export.mov", bytes: 1000)
        let finished = Flag()
        // The copier is another process: its own thread, so a loaded cooperative pool cannot
        // hold the second write past the 1.5 s the wait asks for (it once came 13 s late on CI).
        Thread {
            Thread.sleep(forTimeInterval: 0.7)
            if let handle = try? FileHandle(forWritingTo: file) {
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: Data(repeating: 0x41, count: 1000))
                try? handle.close()
            }
            finished.set()
        }.start()
        // Two still checks 150 ms apart would take the stall for the end.
        let settled = await FileSettle.wait(for: file, interval: .milliseconds(150))
        #expect(settled == .steady)
        #expect(finished.isSet, "the wait outlasted the stall")
        #expect(FileSettle.snapshot(file)?.size == 2000)
    }

    /// A file moved in with an old date is complete: the checks alone settle it.
    @Test func aFileThatArrivesCompleteTakesTheChecksAlone() async throws {
        let temp = TempDir()
        let file = temp.file("moved.png")
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-3600)], ofItemAtPath: file.path)
        #expect(await FileSettle.wait(for: file, interval: .milliseconds(20), quiet: 600) == .steady)
    }

    /// A clock that moves only when the wait sleeps.
    final class FakeClock: @unchecked Sendable {
        private let lock = NSLock()
        private var time: Date
        init(_ start: Date) { time = start }
        var now: Date { lock.withLock { time } }
        func sleep(_ duration: Duration) { lock.withLock { time += Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18 } }
    }

    /// G6b on a fake clock: a file that arrived whole settles after the two checks (0.6 s, as
    /// before the quiet time came in); one written a moment ago waits until it is 1.5 s old
    /// (the next check after, 1.8 s, when the float sum falls just short).
    @Test func aWholeFileTakesTheChecksAndAGrowingOneWaitsForQuiet() async throws {
        let temp = TempDir()
        let start = Date(timeIntervalSince1970: 2_000_000_000)
        for (whole, expected) in [(true, 0.59 ... 0.61), (false, 1.49 ... 1.81)] {
            let file = temp.file("shot-\(whole).png")
            try FileManager.default.setAttributes([.modificationDate: start], ofItemAtPath: file.path)
            let clock = FakeClock(start)
            let settled = await FileSettle.wait(for: file, quiet: whole ? 0 : FileSettle.quiet, now: { clock.now }, sleep: { clock.sleep($0) })
            #expect(settled == .steady)
            #expect(expected.contains(clock.now.timeIntervalSince(start)), "whole \(whole): \(clock.now.timeIntervalSince(start)) s")
        }
    }

    /// What counts as arriving whole, on fixed times.
    @Test func arrivingWholeIsARenameAScreenshotOrAnOldDate() {
        let seen = Date(timeIntervalSince1970: 2_000_000_000)
        #expect(FileSettle.arrivedWhole(renamed: true, isScreenshot: false, modified: seen, firstSeen: seen), "renamed into place")
        #expect(FileSettle.arrivedWhole(renamed: false, isScreenshot: true, modified: seen, firstSeen: seen), "a screenshot by folder and name")
        #expect(FileSettle.arrivedWhole(renamed: false, isScreenshot: false, modified: seen - 1, firstSeen: seen), "a second old when first seen")
        #expect(!FileSettle.arrivedWhole(renamed: false, isScreenshot: false, modified: seen - 0.3, firstSeen: seen), "written a moment ago")
        #expect(!FileSettle.arrivedWhole(renamed: false, isScreenshot: false, modified: nil, firstSeen: seen))
        let created = FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsFile | kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemModified)
        #expect(!FolderWatcher.isRenamedIntoPlace(created))
        #expect(FolderWatcher.isRenamedIntoPlace(FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsFile | kFSEventStreamEventFlagItemRenamed)))
        #expect(!FolderWatcher.isRenamedIntoPlace(created | FSEventStreamEventFlags(kFSEventStreamEventFlagItemRenamed)), "renamed, then written")
        // The screenshot rule: an image named as macOS names them, in its screenshot folder.
        #expect(WatchedFolders.isScreenshot(URL(fileURLWithPath: "/shots/Screenshot 2026-11-20 at 18.00.00.png"), kind: .image, folder: "/shots", screenshots: "/shots"))
        #expect(!WatchedFolders.isScreenshot(URL(fileURLWithPath: "/shots/export.png"), kind: .image, folder: "/shots", screenshots: "/shots"))
        #expect(!WatchedFolders.isScreenshot(URL(fileURLWithPath: "/elsewhere/Screenshot 1.png"), kind: .image, folder: "/elsewhere", screenshots: "/shots"))
    }

    /// What may skip the burst: a screenshot, renamed into place, of the last minute.
    @Test func aFreshScreenshotIsNamedRenamedAndRecent() {
        let seen = Date(timeIntervalSince1970: 2_000_000_000)
        func fresh(renamed: Bool = true, isScreenshot: Bool = true, age: TimeInterval?) -> Bool {
            FileSettle.isFreshScreenshot(renamed: renamed, isScreenshot: isScreenshot, modified: age.map { seen - $0 }, firstSeen: seen)
        }
        #expect(fresh(age: 0) && fresh(age: 6), "at once, or once its thumbnail went")
        #expect(!fresh(renamed: false, age: 0))
        #expect(!fresh(isScreenshot: false, age: 0))
        #expect(!fresh(age: 3600), "an old one, unpacked or moved in")
        #expect(!fresh(age: -3600) && !fresh(age: nil), "a date that says nothing")
        // As macOS names them in other languages, the accent in either Unicode form.
        for name in ["Captura de pantalla 2026-12-27 a les 10.00.00.png", "Bildschirmfoto 2026-12-27 um 10.00.00.png", "Schermata 2026-12-27 alle 10.00.00.png",
                     "Capture d’écran 2026-12-27 à 10.00.00.png".decomposedStringWithCanonicalMapping, "スクリーンショット 2026-12-27 10.00.00.png"] {
            #expect(WatchedFolders.isScreenshot(URL(fileURLWithPath: "/shots/" + name), kind: .image, folder: "/shots", screenshots: "/shots"), "\(name)")
        }
        #expect(!WatchedFolders.isScreenshot(URL(fileURLWithPath: "/shots/Screen Recording 1.mov"), kind: .video, folder: "/shots", screenshots: "/shots"))
    }

    /// The short check takes a whole PNG only; anything else is left to the ordinary wait.
    @Test func onlyAWholeStillPNGPassesTheShortCheck() async throws {
        let temp = TempDir()
        let whole = temp.png("whole.png")
        #expect(await FileSettle.isWholeScreenshot(whole))
        let half = temp.file("half.png")
        try pngData().dropLast(5).write(to: half)
        #expect(await FileSettle.isWholeScreenshot(half) == false, "a writer that stalled")
        #expect(await FileSettle.isWholeScreenshot(temp.file("other.png")) == false, "not a PNG")
        #expect(await FileSettle.isWholeScreenshot(temp.file("empty.png", bytes: 0)) == false)
        let locked = temp.png("locked.png")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
        #expect(await FileSettle.isWholeScreenshot(locked) == false, "the ordinary way tells the person")
        // During the check: replaced by another whole PNG, then removed. The first wait of the
        // check is 80 ms; a change that comes late would find it over, so it goes on throughout.
        let changing = temp.png("changing.png")
        let stop = Flag()
        Thread {
            var age = 0.0
            while !stop.isSet {
                age += 10
                try? FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -age)], ofItemAtPath: changing.path)
                usleep(2000)
            }
        }.start()
        #expect(await FileSettle.isWholeScreenshot(changing) == false)
        stop.set()
        try FileManager.default.removeItem(at: whole)
        #expect(await FileSettle.isWholeScreenshot(whole) == false)
    }

    /// A much larger file that took the name is not loaded to look at its end.
    @Test func theShortCheckReadsOnlyThePNGsEnd() throws {
        let temp = TempDir()
        let handle = try FileHandle(forReadingFrom: temp.file("grown.png", bytes: 100_000))
        defer { try? handle.close() }
        #expect(FileSettle.bytes(12, before: 1000, of: handle)?.count == 12)
        #expect(FileSettle.bytes(12, before: 12, of: handle) == nil, "nothing but the end is no picture")
    }

    @Test func aFileThatGoesAwayDoesNotSettle() async {
        let temp = TempDir()
        let file = temp.file("a.png")
        try? FileManager.default.removeItem(at: file)
        #expect(await FileSettle.wait(for: file, interval: .milliseconds(20)) == .unsettled)
    }

    @Test func anEmptyFileDoesNotSettle() async {
        let temp = TempDir()
        let file = temp.file("a.png", bytes: 0)
        #expect(await FileSettle.wait(for: file, interval: .milliseconds(20), timeout: .milliseconds(300)) == .unsettled)
    }

    /// W7: a still file L'Esclop may not open says so at once, instead of waiting out the timeout.
    @Test func aFileThatCannotBeOpenedIsUnreadable() async throws {
        let temp = TempDir()
        let file = temp.file("locked.png")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path) }
        // Measured against the timeout, not a guess at "at once": under a full run's load the
        // 20 ms checks took up to 14 s on a CI runner.
        let clock = ContinuousClock()
        let started = clock.now
        let timeout = Duration.seconds(60)
        #expect(await FileSettle.wait(for: file, interval: .milliseconds(20), timeout: timeout) == .unreadable)
        #expect(clock.now - started < timeout, "no wait for the timeout")
    }
}

/// The files the watcher waited for, and whether they had arrived whole.
final class Waits: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String] = []
    func add(_ name: String, _ whole: Bool) { lock.withLock { stored.append("\(name) \(whole)") } }
    var all: [String] { lock.withLock { stored } }
}

final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.withLock { value = true } }
    var isSet: Bool { lock.withLock { value } }
}

/// Which reported files the watcher drops by path alone, before `WatchPlan` sees them.
@Suite struct WatchedSubfoldersTests {
    func drops(_ file: String, _ folders: String...) -> Bool {
        FolderWatcher.Subfolders(of: folders).contain(file)
    }

    @Test func filesInSubfoldersAreDropped() {
        #expect(!drops("/w/Shots/a.png", "/w/Shots"))
        #expect(drops("/w/Shots/project/a.png", "/w/Shots"))
        #expect(drops("/w/Shots/project/node_modules/x/a.png", "/w/Shots"))
        #expect(drops("/private/tmp/shots/project/a.png", "/tmp/shots"))
        #expect(drops("/w/Shots/project/a.png", "/w/Shots/"))
    }

    @Test func aWatchedFolderInsideAnotherIsKept() {
        #expect(!drops("/w/a.png", "/w", "/w/in/Shots"))
        #expect(!drops("/w/in/Shots/a.png", "/w", "/w/in/Shots"))
        #expect(drops("/w/in/a.png", "/w", "/w/in/Shots"))
    }

    /// Without proof that the file is in a subfolder, `WatchPlan` decides.
    @Test func whatIsNotSureIsKept() {
        #expect(!drops("/elsewhere/project/a.png", "/w/Shots"), "not below a watched folder")
        #expect(!drops("/w/Shots 2/project/a.png", "/w/Shots"), "a name that only starts the same")
        #expect(!drops("/System/Volumes/Data/w/Shots/project/a.png", "/w/Shots"), "another spelling")
        #expect(!drops("/w/shots/project/a.png", "/w/Shots"), "another case")
        #expect(!drops("/w/Shots/project/shots/a.png", "/w/Shots"), "a watched folder's name")
        #expect(!drops("/w/Shots//a.png", "/w/Shots"))
        #expect(!drops("/w/Shots/./a.png", "/w/Shots"))
        #expect(!drops("/w/Shots/project/../a.png", "/w/Shots"))
        #expect(!drops("a.png", "/w/Shots"))
        #expect(!drops("/w/Shots/project/a.png"))
    }

    @Test func theRootOfADisk() {
        #expect(!drops("/a.png", "/"))
        #expect(drops("/w/a.png", "/"))
        #expect(!drops("/w/Shots/\u{301}a.png", "/", "/w/Shots"), "a mark after the slash is part of the name")
        #expect(!drops("/Volumes/My Disk/a.png", "/Volumes/My Disk"))
        #expect(drops("/Volumes/My Disk/sub/a.png", "/Volumes/My Disk"))
    }

    /// The rule that matters: no file `WatchPlan` would take is ever dropped. Every pair of
    /// watched folders from a real tree, each listed under many spellings, against a file in every
    /// folder of that tree, reported under many spellings.
    @Test func noFileWatchPlanTakesIsDropped() throws {
        let parent = TempDir()
        let top = parent.url.path
        let names = ["Shots", "Shots 2", "Caf\u{e9}", "stra\u{df}e", "a.b", "\u{65e5}\u{672c}", "private"]
        var tree = ["", "/Shots/Shots", "/Shots/Caf\u{e9}/deep", "/Shots 2/private/Shots"] + names.map { "/" + $0 } + names.map { "/Shots/in/" + $0 }
        for folder in tree { try FileManager.default.createDirectory(atPath: top + folder, withIntermediateDirectories: true) }
        tree.append("/Shots/in")
        try FileManager.default.createSymbolicLink(atPath: top + "/link", withDestinationPath: top + "/Shots/in")
        func spellings(_ path: String) -> [String] {
            let short = path.hasPrefix("/private/") ? String(path.dropFirst(8)) : path
            return [short, "/private" + short, "/System/Volumes/Data/private" + short].flatMap { path in
                [path, path.uppercased(), path.lowercased(), path.decomposedStringWithCanonicalMapping, path.precomposedStringWithCanonicalMapping]
            }
        }
        // As Settings may list a folder: any spelling, a slash at the end, through a symlink.
        let listed = tree.flatMap { spellings(top + $0).flatMap { [$0, $0 + "/"] } } + [top + "/link", top + "/link/Shots", "/", top + "/not there"]
        let folders = Array(Set(listed.map { WatchPlan.canonical($0).path })).sorted()
        // As `WatchedFolders.received` reads a reported path.
        let files = Array(Set(tree.flatMap { folder in
            ["/new.png", "/\u{301}new.png", "/./new.png", "//new.png"].flatMap { spellings(top + folder + $0) }
        } + ["/new.png", "/tmp/new.png", "/private/tmp/new.png"])).map { ($0, URL(fileURLWithPath: $0).resolvingSymlinksInPath()) }
        let limits: (MediaKind) -> (min: Int, max: Int) = { _ in (min: 0, max: .max) }
        // What `WatchPlan` takes is a union over the folders, so each is asked once per file.
        let taken = folders.map { folder in
            let target = [WatchTarget(folder: URL(fileURLWithPath: folder), kinds: [.image])]
            return files.map { WatchPlan.decide($0.1, targets: target, size: 1, isMarked: false, justWritten: false, limits: limits).kind != nil }
        }
        var kept = 0, dropped = 0, wrong: [String] = []
        for (i, one) in folders.enumerated() {
            for (j, other) in folders.enumerated() where j >= i {
                let subfolders = FolderWatcher.Subfolders(of: [one, other])
                for (k, file) in files.enumerated() {
                    let takes = taken[i][k] || taken[j][k]
                    if takes { kept += 1 }
                    guard subfolders.contain(file.0) else { continue }
                    dropped += 1
                    if takes { wrong.append("\(file.0) with \(one) and \(other)") }
                }
            }
        }
        #expect(wrong.isEmpty, "\(wrong.count) wrong: \(wrong.prefix(5))")
        #expect(kept > 1000 && dropped > 1000, "both sides are tried: \(kept) taken, \(dropped) dropped")
    }
}

/// The watcher end to end: real FSEvents on a temporary folder, the test engine behind the model.
@MainActor @Suite(.serialized) struct WatchedFoldersTests {
    @MainActor struct Rig {
        let harness: Harness
        let folder: URL
        let folders: WatchedFolders
        var store: PipelineStore

        /// Without `events` the stream is stopped and only the test reports files, through
        /// `received`. For tests of bursts: under load FSEvents reported part of a burst after
        /// its window closed, or reported again the files a test had handed over.
        init(failure: EsclopError? = nil, pipelines: [Pipeline] = [], delay: Duration = .zero, alsoWatching extra: [String] = [], events: Bool = true) throws {
            harness = Harness(failure: failure, delay: delay)
            folder = harness.temp.url.appendingPathComponent("Shots", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            // Only these folders: the defaults would also watch the real Desktop for videos.
            try EsclopSettings.imageDirs.set([folder.path] + extra, in: harness.settings.store)
            for (_, _, list) in WatchPlan.lists where list.key != EsclopSettings.imageDirs.key { try list.set([], in: harness.settings.store) }
            try EsclopSettings.enableAutomaticImageOptimisations.set(true, in: harness.settings.store)
            store = PipelineStore(directory: EsclopLocations(support: harness.temp.url.appendingPathComponent("support", isDirectory: true)).pipelines, useTrash: false)
            try FileManager.default.createDirectory(at: store.directory, withIntermediateDirectories: true)
            for pipeline in pipelines { _ = try store.save(pipeline) }
            let store = store
            folders = WatchedFolders(model: harness.model, pipelines: { (try? store.list()) ?? [] })
            folders.burstWindow = .milliseconds(300)
            folders.settle = { await FileSettle.wait(for: $0, interval: .milliseconds(100), quiet: $1 ? 0 : FileSettle.quiet) }
            folders.refresh()
            if !events { folders.watcher?.stop() }
        }

        /// A file written in one go, the way screencapture saves a screenshot.
        func land(_ name: String, bytes: Int = 100_000, in other: URL? = nil) -> URL {
            let file = (other ?? folder).appendingPathComponent(name)
            try? Data(repeating: 0x41, count: bytes).write(to: file, options: .atomic)
            return file
        }

        /// A screenshot as macOS saves it: a temporary file, whole, renamed into place. The rig's
        /// folder is not the screenshot folder until `takesScreenshots`.
        func shoot(_ name: String, bytes: Int = 100_000, age: TimeInterval = 0) throws -> URL {
            let file = folder.appendingPathComponent(name)
            let staging = folder.appendingPathComponent(".\(name)-tmp")
            let end = Data([0, 0, 0, 0, 0x49, 0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82])
            try (Data(repeating: 0x41, count: bytes - end.count) + end).write(to: staging)
            if age > 0 { try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -age)], ofItemAtPath: staging.path) }
            #expect(rename(staging.path, file.path) == 0)
            return file
        }

        /// Bursts that close only when the test is over: what runs, started early.
        func takesScreenshots(burstWindow: Duration = .seconds(3600)) {
            let path = folder.path
            folders.screenshotFolder = { path }
            folders.burstWindow = burstWindow
        }
    }

    /// A screenshot that comes alone does not wait for its burst to close.
    @Test func aFreshScreenshotStartsBeforeItsBurstCloses() async throws {
        let rig = try Rig()
        rig.takesScreenshots()
        _ = try rig.shoot("Screenshot 1.png")
        #expect(await eventually { rig.harness.model.recent.count == 1 })
        #expect(rig.harness.requests.requests.first?.origin == .watchedFolder)
        // The next one waits: with the first it may be the start of a copy.
        let second = try rig.shoot("Screenshot 2.png")
        rig.folders.received([second], renamed: [second])
        try await Task.sleep(for: .seconds(1))
        #expect(rig.harness.requests.requests.count == 1)
        rig.folders.stop()
    }

    /// Without every proof a file waits for its burst, as any other.
    @Test func whatIsNotAFreshScreenshotAloneWaitsForItsBurst() async throws {
        func waits(_ why: Comment, _ rig: Rig, _ files: [URL], renamed: Bool = true) async throws {
            rig.folders.received(files, renamed: renamed ? Set(files) : [])
            try await Task.sleep(for: .milliseconds(600))
            #expect(rig.harness.requests.requests.isEmpty, why)
            #expect(rig.folders.inFlight.count == files.count, "picked up: \(why)")
            rig.folders.stop()
        }
        func rig() throws -> Rig {
            let rig = try Rig()
            rig.takesScreenshots()
            return rig
        }
        var one = try rig()
        try await waits("two together", one, [try one.shoot("Screenshot 1.png"), try one.shoot("Screenshot 2.png")])
        one = try rig()
        try await waits("an old one", one, [try one.shoot("Screenshot 1.png", age: 3600)])
        one = try rig()
        try await waits("another name", one, [try one.shoot("export.png")])
        one = try rig()
        try await waits("half written", one, [one.land("Screenshot 1.png")])
        one = try rig()
        one.folders.screenshotFolder = { "/elsewhere" }
        try await waits("another folder", one, [try one.shoot("Screenshot 1.png")])
    }

    /// The one that started early still counts: with it, five are too many, and the notice
    /// offers the four it left alone.
    @Test func aScreenshotStartedEarlyCountsInItsBurst() async throws {
        let rig = try Rig()
        rig.takesScreenshots(burstWindow: .seconds(6))
        _ = try rig.shoot("Screenshot 1.png")
        #expect(await eventually { rig.harness.requests.requests.count == 1 })
        let rest = try (2 ... 5).map { try rig.shoot("Screenshot \($0).png") }
        rig.folders.received(rest, renamed: Set(rest))
        #expect(await eventually { rig.harness.model.cards.contains { $0.noticeAction != nil } })
        #expect(rig.harness.requests.requests.count == 1, "the four were left alone")
        let words = rig.harness.model.cards.compactMap { card -> String? in
            guard case let .notice(_, detail) = card.phase else { return nil }
            return detail
        }
        #expect(words == [WatchedFolders.tooManyDetail(PathInput.abbreviate(rig.folder), started: true)], "it does not say all were left alone")
        rig.harness.model.perform(.optimiseAnyway, on: try #require(rig.harness.model.cards.first { $0.noticeAction != nil }))
        #expect(await eventually { rig.harness.requests.requests.count == 5 })
        rig.folders.stop()
    }

    /// A screenshot with nothing to gain gets no mark, and FSEvents repeats its rename when its
    /// attributes change a moment later: it runs once. A new file under its name runs.
    @Test func anUnchangedScreenshotRunsOnceAndItsReplacementRuns() async throws {
        let rig = try Rig(failure: .alreadySmaller)
        rig.takesScreenshots(burstWindow: .milliseconds(300))
        let file = try rig.shoot("Screenshot 1.png")
        #expect(await eventually { rig.harness.requests.requests.count == 1 })
        for _ in 0 ..< 10 {
            rig.folders.received([file], renamed: [file])
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(rig.harness.requests.requests.count == 1)
        _ = try rig.shoot("Screenshot 1.png", bytes: 120_000)
        #expect(await eventually { rig.harness.requests.requests.count == 2 })
        #expect(await eventually { rig.folders.inFlight.isEmpty })
        rig.folders.stop()
    }

    /// Only a change of the watched file runs its workflow again: a second run would write over
    /// what someone did to a file the first one made.
    @Test func aWorkflowsOwnFileThatChangedDoesNotRunItAgain() async throws {
        let out = TempDir(), inbox = TempDir()
        let export = out.url.appendingPathComponent("export.png"), finished = out.url.appendingPathComponent("finished.png")
        for optimisesFirst in [false, true] {
            let steps: [PipelineStep] = (optimisesFirst ? [.optimise()] : []) + [.copy(to: export.path), .stripExif, .copy(to: finished.path)]
            let rig = try Rig(pipelines: [Pipeline(name: "Send", triggers: [.folder(inbox.url.path)], sections: [PipelineSection(kind: .image, steps: steps)])], events: false)
            rig.folders.settle = { _, _ in .steady }
            let mine = Data(repeating: 0x43, count: 12345)
            if optimisesFirst { rig.harness.afterwards.edit { _ in } }
            rig.harness.afterwards.edit { try? mine.write(to: $0, options: .atomic) }
            rig.folders.received([inbox.png(optimisesFirst ? "second.png" : "first.png")])
            #expect(await eventually { rig.harness.requests.requests.count == (optimisesFirst ? 2 : 1) && rig.folders.inFlight.isEmpty })
            try await Task.sleep(for: .milliseconds(200))
            #expect(rig.harness.requests.requests.count == (optimisesFirst ? 2 : 1))
            #expect(try Data(contentsOf: export) == mine)
            #expect(!FileManager.default.fileExists(atPath: finished.path))
            rig.folders.stop()
        }
    }

    /// Nor does a change of the watched file once the workflow made or moved something: the second
    /// run would put the new file over that, here the only original left.
    @Test(arguments: ["fork(location: \"OUT/kept.png\") -> optimise", "move(to: \"OUT/kept.png\") -> copy(to: \"OUT/work.png\") -> optimise -> copy(to: \"IN/shot.png\")"])
    func aWorkflowThatMadeSomethingDoesNotRunAgain(steps: String) async throws {
        let out = TempDir(), inbox = TempDir()
        let kept = out.url.appendingPathComponent("kept.png"), source = inbox.png("shot.png")
        let original = try Data(contentsOf: source), next = Data(repeating: 0x44, count: 131_072)
        let parsed = try PipelineParser.parseSteps(steps.replacingOccurrences(of: "OUT", with: out.url.path).replacingOccurrences(of: "IN", with: inbox.url.path))
        let rig = try Rig(pipelines: [Pipeline(name: "Keep", triggers: [.folder(inbox.url.path)], sections: [PipelineSection(kind: .image, steps: parsed)])], events: false)
        defer { rig.folders.stop() }
        rig.folders.settle = { _, _ in .steady }
        rig.harness.meanwhile.edit { _ in try? next.write(to: source, options: .atomic) }
        rig.folders.received([source])
        #expect(await eventually { !rig.harness.requests.requests.isEmpty && rig.folders.inFlight.isEmpty })
        #expect(rig.harness.requests.requests.count == 1)
        #expect(try Data(contentsOf: kept) == original)
        #expect(try Data(contentsOf: source) == next)
        guard case .failed = rig.harness.model.cards.first?.phase else {
            Issue.record("the file is not tried again by itself, so the result says what happened")
            return
        }
    }

    /// A file edited while its job runs gets one more pass, which waits until it is still, and the
    /// first run shows nothing: the early screenshot, an ordinary file, and one in a batch.
    @Test func aFileEditedDuringItsJobRunsAgainOnce() async throws {
        let rig = try Rig()
        rig.takesScreenshots(burstWindow: .milliseconds(300))
        let waits = Waits()
        rig.folders.settle = { url, whole in
            waits.add(url.lastPathComponent, whole)
            return await FileSettle.wait(for: url, interval: .milliseconds(20), quiet: 0)
        }
        func edit() {
            rig.harness.meanwhile.edit { try? Data(repeating: 0x43, count: 130_000).write(to: $0, options: .atomic) }
        }
        edit()
        _ = try rig.shoot("Screenshot 1.png")
        #expect(await eventually { rig.harness.model.recent.count == 1 })
        #expect(rig.harness.model.recent.first?.bytesBefore == 130_000, "the newer version")
        #expect(rig.harness.requests.requests.count == 2)
        #expect(waits.all == ["Screenshot 1.png false"], "it started early, and then waited as a file that may be growing")
        #expect(rig.harness.model.cards.count == 1, "one card, the result's")
        #expect(rig.harness.model.failedCards.isEmpty)
        #expect(!rig.harness.announcements.texts.contains { $0.contains("changed while") })

        edit()
        rig.folders.received([rig.land("export.png")])
        #expect(await eventually { rig.harness.model.recent.count == 2 })
        #expect(rig.harness.requests.requests.count == 4)
        #expect(rig.harness.model.recent.first?.bytesBefore == 130_000)
        #expect(rig.harness.model.cards.count == 2)

        edit()
        rig.folders.received((1 ... 4).map { rig.land("batch \($0).png") })
        #expect(await eventually { rig.harness.model.recent.count == 6 })
        #expect(rig.harness.model.batch?.rows.count == 4)
        #expect(rig.harness.model.batch?.rows.allSatisfy { $0.result != nil } == true)
        rig.folders.stop()
    }

    /// Edited again during the second pass: that is the last one until a new event.
    @Test func aFileThatKeepsChangingIsLeftAloneAfterItsSecondPass() async throws {
        let rig = try Rig()
        // The edits are events too: they wait in a burst that never closes.
        rig.folders.burstWindow = .seconds(3600)
        rig.folders.settle = { _, _ in .steady }
        for size in [110_000, 120_000, 130_000] {
            rig.harness.meanwhile.edit { try? Data(repeating: 0x43, count: size).write(to: $0) }
        }
        let file = rig.land("log.png")
        rig.folders.optimiseAnyway([file])
        #expect(await eventually { rig.harness.requests.requests.count == 2 })
        try await Task.sleep(for: .milliseconds(600))
        #expect(rig.harness.requests.requests.count == 2)
        #expect(AppModel.size(of: file) == 120_000, "never replaced")
        #expect(rig.harness.model.cards.isEmpty && rig.harness.model.recent.isEmpty)
        rig.folders.stop()
    }

    /// A run the person started says what happened and does not start again by itself.
    @Test func aFileEditedDuringAManualJobSaysSo() async throws {
        let harness = Harness()
        harness.meanwhile.edit { try? Data(repeating: 0x43, count: 130_000).write(to: $0) }
        let file = harness.temp.file("a.png", bytes: 100_000)
        let report = await harness.model.run(harness.job(file))
        #expect(report.failures.map(\.error) == [.changedMeanwhile])
        #expect(harness.requests.requests.count == 1)
        #expect(harness.model.failedCards.count == 1)
        #expect(AppModel.size(of: file) == 130_000)
        let words = CardPresentation.message(for: EsclopError.changedMeanwhile)
        #expect(words == EsclopError.changedMeanwhile.description)
        #expect(Strings.text(words, locale: Locale(identifier: "ca")).hasPrefix("El fitxer ha canviat mentre"))
    }

    /// While L'Esclop works, a new file can be a pipeline's own, not yet noted as written.
    @Test func aScreenshotWaitsForItsBurstWhileAJobRuns() async throws {
        let rig = try Rig(delay: .seconds(3600))
        rig.takesScreenshots()
        let job = Task { await rig.harness.model.run(rig.harness.model.factory.job(for: rig.harness.temp.png("other.png"), origin: .app)) }
        #expect(await eventually { rig.harness.requests.requests.count == 1 })
        _ = try rig.shoot("Screenshot 1.png")
        #expect(await eventually { !rig.folders.inFlight.isEmpty })
        try await Task.sleep(for: .milliseconds(600))
        #expect(rig.harness.requests.requests.count == 1)
        rig.folders.stop()
        job.cancel()
        _ = await job.value
    }

    @Test func aNewFileIsOptimisedOnceAndShowsAFloatingResult() async throws {
        let rig = try Rig()
        #expect(rig.folders.isWatching)
        #expect(rig.harness.model.watchedFolderCount == 1)
        let file = rig.land("Screenshot.png")
        #expect(await eventually { rig.harness.model.recent.count == 1 })
        let result = try #require(rig.harness.model.recent.first)
        #expect(result.source.lastPathComponent == file.lastPathComponent)
        #expect(rig.harness.requests.requests.first?.origin == .watchedFolder)
        #expect(rig.harness.model.cards.contains { $0.source.lastPathComponent == "Screenshot.png" }, "a floating result")
        // The engine rewrote the file in place, which is a new event for it; L'Esclop wrote it,
        // so it is not optimised again. Repeated events for one file count once too.
        rig.folders.received([file, file])
        try await Task.sleep(for: .seconds(2))
        #expect(rig.harness.requests.requests.count == 1, "nothing is optimised twice")
        rig.folders.stop()
    }

    /// TypeScript shares `.ts` with video: a watched folder leaves it alone and says nothing,
    /// however many land together, and still takes a transport stream.
    @Test func aNewTypeScriptFileIsNotTakenForAVideo() async throws {
        let rig = try Rig()
        try EsclopSettings.enableAutomaticVideoOptimisations.set(true, in: rig.harness.settings.store)
        try EsclopSettings.videoDirs.set([rig.folder.path], in: rig.harness.settings.store)
        rig.folders.refresh()
        // Over the smallest size for a video, so only what they hold keeps them out.
        rig.folders.received((1 ... 30).map { rig.land("module \($0).ts", bytes: 300_000) })
        #expect(rig.folders.inFlight.isEmpty)
        let video = rig.folder.appendingPathComponent("clip.ts")
        let packet = Data([0x47, 0x40, 0x00, 0x10, 0x00] + [UInt8](repeating: 0xFF, count: 183))
        try Data((0 ..< 1600).flatMap { _ in packet }).write(to: video, options: .atomic)
        rig.folders.received([video])
        #expect(rig.folders.inFlight.count == 1)
        #expect(await eventually { !rig.harness.requests.requests.isEmpty })
        #expect(rig.harness.requests.requests.map { $0.sources.first?.lastPathComponent } == ["clip.ts"])
        #expect(!rig.harness.model.cards.contains { $0.source.lastPathComponent.hasPrefix("module") })
        rig.folders.stop()
    }

    @Test func aMarkedFileIsLeftAlone() async throws {
        let rig = try Rig()
        let file = rig.folder.appendingPathComponent("done.png")
        let staging = rig.harness.temp.file("staging/done.png")
        try OptimisedMark.set(staging, note: "test")
        try FileManager.default.moveItem(at: staging, to: file)
        let other = rig.land("new.png")
        #expect(await eventually { rig.harness.model.recent.count == 1 })
        try await Task.sleep(for: .seconds(1))
        #expect(rig.harness.requests.requests.map { $0.sources.first?.lastPathComponent } == [other.lastPathComponent])
        rig.folders.stop()
    }

    /// G5 end to end: the ignore file, a skipped format and the pixel limits leave their files
    /// alone; the file that passes them all is optimised.
    @Test func aFoldersRulesLeaveTheirFilesAlone() async throws {
        let rig = try Rig()
        let rules = FolderRules(folder: rig.folder.path, skipFormats: ["gif"], minPixels: 100)
        // Real PNGs of a few hundred bytes: the size limit would leave them alone first.
        try EsclopSettings.minImageSizeKB.set(0, in: rig.harness.settings.store)
        try EsclopSettings.watchedFolderRules.set([String(decoding: try JSONEncoder().encode(rules), as: UTF8.self)], in: rig.harness.settings.store)
        try "# test\nignored-*\n".write(to: rig.folder.appendingPathComponent(".esclopignore"), atomically: true, encoding: .utf8)
        rig.folders.refresh()
        try pngData(width: 64, height: 64).write(to: rig.folder.appendingPathComponent("tiny.png"), options: .atomic)
        _ = rig.land("ignored-shot.png")
        _ = rig.land("anim.gif")
        try pngData(width: 300, height: 200).write(to: rig.folder.appendingPathComponent("wide.png"), options: .atomic)
        #expect(await eventually { rig.harness.model.recent.count == 1 })
        try await Task.sleep(for: .seconds(2))
        #expect(rig.harness.requests.requests.map { $0.sources.first?.lastPathComponent } == ["wide.png"])
        rig.folders.stop()
    }

    @Test func pauseStopsTheWatcher() async throws {
        let rig = try Rig()
        rig.harness.model.onPauseChange = { [folders = rig.folders] in folders.refresh() }
        rig.harness.model.setPaused(true)
        #expect(rig.folders.isWatching == false)
        #expect(rig.harness.model.watchedFolderCount == 0)
        _ = rig.land("while-paused.png")
        try await Task.sleep(for: .seconds(2))
        #expect(rig.harness.requests.requests.isEmpty, "paused: nothing is optimised")
        rig.harness.model.setPaused(false)
        #expect(rig.folders.isWatching)
        _ = rig.land("after.png")
        #expect(await eventually { rig.harness.model.recent.count == 1 })
        #expect(rig.harness.requests.requests.map { $0.sources.first?.lastPathComponent } == ["after.png"])
        rig.folders.stop()
    }

    @Test func aFileStillBeingWrittenWaitsBeforeItIsOptimised() async throws {
        let rig = try Rig()
        let file = rig.folder.appendingPathComponent("Recording.png")
        FileManager.default.createFile(atPath: file.path, contents: Data(repeating: 0x41, count: 10000))
        let handle = try FileHandle(forWritingTo: file)
        for _ in 0 ..< 15 {
            try handle.seekToEnd()
            try handle.write(contentsOf: Data(repeating: 0x41, count: 10000))
            try await Task.sleep(for: .milliseconds(80))
            #expect(rig.harness.requests.requests.isEmpty, "not while it grows")
        }
        try handle.close()
        #expect(await eventually { rig.harness.model.recent.count == 1 })
        #expect(rig.harness.model.recent.first?.bytesBefore == 160_000, "the whole file, once it stopped")
        rig.folders.stop()
    }

    @Test func aPipelineTriggerRunsThePipelineInstead() async throws {
        let out = TempDir()
        let rigFolder = TempDir()
        let pipeline = Pipeline(
            name: "Shots to web", triggers: [.folder(rigFolder.url.path)],
            sections: [PipelineSection(kind: .image, steps: [.copy(to: out.url.path)])]
        )
        let rig = try Rig(pipelines: [pipeline])
        try EsclopSettings.imageDirs.set([], in: rig.harness.settings.store)
        rig.folders.refresh()
        #expect(rig.folders.targets.map(\.pipeline) == ["Shots to web"])
        let file = rigFolder.url.appendingPathComponent("shot.png")
        try pngData().write(to: file, options: .atomic)
        let copied = out.url.appendingPathComponent("shot.png")
        #expect(await eventually { FileManager.default.fileExists(atPath: copied.path) }, "the pipeline's copy step ran")
        #expect(rig.harness.requests.requests.allSatisfy { $0.origin == .watchedFolder })
        rig.folders.stop()
    }

    /// W1: a burst in one folder leaves the same kind in another folder alone.
    @Test func aBurstInOneFolderDoesNotSkipAnotherFolder() async throws {
        let other = TempDir()
        let rig = try Rig(alsoWatching: [other.url.path], events: false)
        for index in 1 ... 5 { rig.folders.received([rig.land("unzipped \(index).png")]) }
        rig.folders.received([rig.land("Screenshot.png", in: other.url)])
        #expect(await eventually { rig.harness.model.recent.count == 1 })
        #expect(rig.harness.model.recent.first?.source.lastPathComponent == "Screenshot.png")
        #expect(rig.harness.model.cards.contains { if case .notice = $0.phase { return true } else { return false } })
        try await Task.sleep(for: .seconds(1))
        #expect(rig.harness.requests.requests.count == 1, "only the other folder's screenshot")
        rig.folders.stop()
    }

    /// W2: a watched folder renamed away is missing at once, and watched again when it is back;
    /// one that did not exist yet is watched as soon as it is created.
    @Test func aRenamedOrNewFolderIsNoticed() async throws {
        let parent = TempDir()
        let later = parent.url.appendingPathComponent("Later", isDirectory: true)
        let rig = try Rig(alsoWatching: [later.path])
        // By path: a folder's URL loses its trailing slash while the folder is not there.
        func status(_ folder: URL) -> FolderStatus? { rig.folders.statuses.first { $0.key.path == WatchPlan.canonical(folder.path).path }?.value }
        #expect(status(rig.folder) == .watching)
        #expect(status(later) == .missing)
        let moved = rig.harness.temp.url.appendingPathComponent("Shots old", isDirectory: true)
        try FileManager.default.moveItem(at: rig.folder, to: moved)
        #expect(await eventually(.seconds(10)) { status(rig.folder) == .missing }, "the rename is seen")
        #expect(rig.harness.model.watchedFolderCount == 0)
        try FileManager.default.moveItem(at: moved, to: rig.folder)
        #expect(await eventually(.seconds(10)) { status(rig.folder) == .watching }, "and the way back")
        try FileManager.default.createDirectory(at: later, withIntermediateDirectories: true)
        #expect(await eventually(.seconds(10)) { status(later) == .watching })
        _ = rig.land("new.png", in: later)
        #expect(await eventually { rig.harness.model.recent.count == 1 }, "a file in the new folder is optimised")
        rig.folders.stop()
    }

    /// Files in subfolders are dropped before anything reads them; a watcher of every change (the
    /// pipelines folder) still hears of them.
    @Test func onlyAWatcherOfEveryChangeHearsOfSubfolders() async throws {
        let parent = TempDir()
        let folder = WatchPlan.canonical(parent.url.path)
        let sub = folder.appendingPathComponent("project", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        let inSub = Flag(), direct = Flag(), everyInSub = Flag()
        let watcher = FolderWatcher { files, _ in
            for file in files {
                if file.lastPathComponent == "sub.png" { inSub.set() }
                if file.lastPathComponent == "direct.png" { direct.set() }
            }
        }
        let every = FolderWatcher(everyChange: true) { files, _ in
            if files.contains(where: { $0.lastPathComponent == "sub.png" }) { everyInSub.set() }
        }
        for one in [watcher, every] {
            #expect(await withCheckedContinuation { done in one.start([folder]) { done.resume(returning: $0) } })
        }
        try Data("x".utf8).write(to: sub.appendingPathComponent("sub.png"))
        #expect(await eventually { everyInSub.isSet })
        try Data("x".utf8).write(to: folder.appendingPathComponent("direct.png"))
        #expect(await eventually { direct.isSet })
        #expect(!inSub.isSet)
        watcher.stop()
        every.stop()
    }

    /// The lists name the folder through a symlink, in another case and Unicode form, and with a
    /// slash at the end, and one watched folder is inside another: a new file in each is optimised.
    @Test func aFolderListedUnderAnotherSpellingIsWatched() async throws {
        let parent = TempDir()
        let real = parent.url.appendingPathComponent("Caf\u{e9}", isDirectory: true)
        let inside = real.appendingPathComponent("Deep/Inside", isDirectory: true)
        let linked = parent.url.appendingPathComponent("Linked", isDirectory: true)
        for folder in [inside, linked] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        let link = parent.url.appendingPathComponent("a link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: linked)
        // The disk may tell case apart; then the folder is listed in its own case.
        let shouted = parent.url.path + "/CAFE\u{301}/"
        let listed = FileManager.default.fileExists(atPath: shouted) ? shouted : parent.url.path + "/Cafe\u{301}/"
        let rig = try Rig(alsoWatching: [listed, inside.path, link.path, parent.url.path])
        _ = rig.land("project.png", in: real.appendingPathComponent("Deep", isDirectory: true))
        for (count, landing) in [("one.png", real), ("two.png", inside), ("three.png", link)].enumerated() {
            _ = rig.land(landing.0, in: landing.1)
            #expect(await eventually { rig.harness.model.recent.count == count + 1 }, "\(landing.0)")
        }
        #expect(Set(rig.harness.model.recent.map(\.source.lastPathComponent)) == ["one.png", "two.png", "three.png"])
        rig.folders.stop()
    }

    /// The watched folder is moved away and a new one takes its place, then the new one changes
    /// the case of its name: files that land there are optimised.
    @Test func aRecreatedFolderIsWatched() async throws {
        let rig = try Rig()
        let moved = rig.harness.temp.url.appendingPathComponent("Shots old", isDirectory: true)
        try FileManager.default.moveItem(at: rig.folder, to: moved)
        #expect(await eventually(.seconds(10)) { rig.harness.model.watchedFolderCount == 0 })
        try FileManager.default.createDirectory(at: rig.folder, withIntermediateDirectories: false)
        #expect(await eventually(.seconds(10)) { rig.harness.model.watchedFolderCount == 1 })
        _ = rig.land("elsewhere.png", in: moved)
        _ = rig.land("new.png")
        #expect(await eventually { rig.harness.model.recent.count == 1 })
        #expect(rig.harness.model.recent.first?.source.lastPathComponent == "new.png")
        let shouted = rig.folder.deletingLastPathComponent().appendingPathComponent("SHOTS", isDirectory: true)
        // The disk may tell case apart; then this is another folder.
        guard FileManager.default.fileExists(atPath: shouted.path) else { return rig.folders.stop() }
        #expect(rename(rig.folder.path, shouted.path) == 0)
        #expect(await eventually(.seconds(10)) { rig.folders.targets.contains { $0.folder.lastPathComponent == "SHOTS" } })
        _ = rig.land("renamed.png", in: shouted)
        #expect(await eventually { rig.harness.model.recent.count == 2 })
        rig.folders.stop()
    }

    /// W3: when FSEvents refuses the stream, nothing claims to be watched.
    @Test func aStreamThatCannotStartIsNotWatching() async throws {
        let tooLong = "/" + Array(repeating: "x", count: 600).joined(separator: "/")
        let rig = try Rig(alsoWatching: [tooLong])
        #expect(await eventually { rig.folders.isWatching == false })
        #expect(rig.folders.statuses[WatchPlan.canonical(rig.folder.path)] == .notWatching)
        #expect(rig.harness.model.watchedFolderCount == 0)
        #expect(FolderRow.problem(.notWatching) != nil, "the Settings row says so")
        let started = await withCheckedContinuation { done in
            FolderWatcher { _, _ in }.start([URL(fileURLWithPath: tooLong)]) { done.resume(returning: $0) }
        }
        #expect(started == false)
    }

    /// W5: making the stream can wait. The root watch opens each folder, and macOS holds that
    /// open while it asks about Desktop, Documents or Downloads; a FIFO holds it the same way until
    /// a writer comes. Files and folders that appear while it waits must both be noticed.
    @Test(.timeLimit(.minutes(1))) func aStreamThatWaitsToBeMadeHoldsNothingUp() async throws {
        let parent = TempDir()
        let pipe = parent.url.appendingPathComponent("pipe")
        let later = parent.url.appendingPathComponent("Later", isDirectory: true)
        #expect(mkfifo(pipe.path, 0o600) == 0)
        let rig = try Rig(alsoWatching: [pipe.path, later.path])
        #expect(rig.folders.isWatching)
        #expect(rig.harness.model.watchedFolderCount == 1)
        try FileManager.default.createDirectory(at: later, withIntermediateDirectories: false)
        _ = rig.land("while-waiting.png")
        // A writer lets FSEvents' open of the FIFO return, and the stream is made. Until that open
        // has started there is no reader, and a writer that does not wait is refused.
        var writer: Int32 = -1
        #expect(await eventually(.seconds(10)) {
            writer = open(pipe.path, O_WRONLY | O_NONBLOCK)
            return writer >= 0
        })
        defer { close(writer) }
        #expect(await eventually { rig.harness.model.recent.count == 1 }, "the file that landed while it waited")
        #expect(rig.harness.model.recent.first?.source.lastPathComponent == "while-waiting.png")
        #expect(rig.harness.model.watchedFolderCount == 2, "the folder created before the stream started")
        rig.folders.stop()
    }

    /// The folder goes away while the stream is being made, after FSEvents looked at it: FSEvents
    /// did not report its way back, so the folder stayed "missing" until the next restart.
    /// A FIFO after it in the list holds the stream there (see above).
    @Test(.timeLimit(.minutes(1))) func aFolderThatMovesWhileTheStreamIsMadeIsSeenComingBack() async throws {
        let parent = TempDir()
        let pipe = parent.url.appendingPathComponent("pipe")
        #expect(mkfifo(pipe.path, 0o600) == 0)
        let rig = try Rig(alsoWatching: [pipe.path])
        // A writer is taken once FSEvents is opening the FIFO: it has looked at the folder by then.
        var writer: Int32 = -1
        let moved = rig.harness.temp.url.appendingPathComponent("Shots old", isDirectory: true)
        #expect(await eventually {
            writer = open(pipe.path, O_WRONLY | O_NONBLOCK)
            return writer >= 0
        })
        defer { close(writer) }
        // Nothing here lets the main actor go, so the stream cannot start before the move.
        try FileManager.default.moveItem(at: rig.folder, to: moved)
        #expect(await eventually { rig.harness.model.watchedFolderCount == 0 })
        try FileManager.default.moveItem(at: moved, to: rig.folder)
        #expect(await eventually(.seconds(10)) { rig.harness.model.watchedFolderCount == 1 }, "the way back is seen")
        _ = rig.land("new.png")
        #expect(await eventually { rig.harness.model.recent.count == 1 })
        rig.folders.stop()
    }

    /// W6: a stream that starts from an event id ends its replay with a history-done event, which
    /// is no change: a watcher of every change (the pipelines folder) hears nothing at start.
    @Test func startingReportsNoChange() async throws {
        let parent = TempDir()
        let heard = Flag()
        let watcher = FolderWatcher(everyChange: true) { _, _ in heard.set() }
        let started = await withCheckedContinuation { done in
            watcher.start([parent.url.appendingPathComponent("untouched")]) { done.resume(returning: $0) }
        }
        #expect(started)
        try await Task.sleep(for: .seconds(1))
        #expect(!heard.isSet, "no change, so no reload")
        watcher.stop()
    }

    /// W4: events for a file that is already on its way, while its job runs, start nothing more.
    @Test func aRepeatedEventDuringTheJobRunsOneJob() async throws {
        let rig = try Rig(delay: .seconds(2))
        let file = rig.land("Screenshot.png")
        #expect(await eventually { !rig.harness.model.cards.isEmpty }, "the job started")
        for _ in 0 ..< 3 {
            rig.folders.received([file])
            try await Task.sleep(for: .milliseconds(300))
        }
        #expect(await eventually { rig.harness.model.recent.count == 1 })
        try await Task.sleep(for: .seconds(1))
        #expect(rig.harness.requests.requests.count == 1)
        #expect(rig.folders.inFlight.isEmpty, "released once the job is done")
        rig.folders.stop()
    }

    /// W5: one file still being written does not hold back the others of its burst.
    @Test func aSlowFileDoesNotHoldAFastOne() async throws {
        let rig = try Rig()
        let slow = rig.folder.appendingPathComponent("Download.png")
        FileManager.default.createFile(atPath: slow.path, contents: Data(repeating: 0x41, count: 10000))
        _ = rig.land("Screenshot.png")
        let handle = try FileHandle(forWritingTo: slow)
        var fastDoneWhileSlowGrew = false
        for _ in 0 ..< 40 {
            try handle.seekToEnd()
            try handle.write(contentsOf: Data(repeating: 0x41, count: 1000))
            try await Task.sleep(for: .milliseconds(60))
            if rig.harness.model.recent.contains(where: { $0.source.lastPathComponent == "Screenshot.png" }) { fastDoneWhileSlowGrew = true }
        }
        try handle.close()
        #expect(fastDoneWhileSlowGrew)
        #expect(await eventually { rig.harness.model.recent.count == 2 }, "the slow one too, once it stopped")
        rig.folders.stop()
    }

    /// Too many files at once are left alone with a notice; its button optimises them after all (W6).
    @Test func tooManyFilesWaitForTheNoticesAnswer() async throws {
        let rig = try Rig(events: false)
        for index in 1 ... 5 { rig.folders.received([rig.land("copied \(index).png")]) }
        #expect(await eventually {
            rig.harness.model.cards.contains { if case .notice = $0.phase { return true } else { return false } }
        })
        let notice = try #require(rig.harness.model.cards.first { if case .notice = $0.phase { return true } else { return false } })
        if case let .notice(title, detail) = notice.phase {
            #expect(title == "More than 4 new images at once")
            #expect(detail.contains("Shots"))
        }
        try await Task.sleep(for: .seconds(1))
        #expect(rig.harness.requests.requests.isEmpty)
        #expect(notice.presentation.actions == [.optimiseAnyway, .dismiss])
        rig.harness.model.perform(.optimiseAnyway, on: notice)
        #expect(!rig.harness.model.cards.contains { $0.id == notice.id }, "the notice goes")
        #expect(await eventually { rig.harness.requests.requests.count == 5 })
        #expect(rig.harness.requests.requests.allSatisfy { $0.origin == .watchedFolder })
        rig.folders.stop()
    }

    /// Two bursts at once: neither notice takes the other's action away.
    @Test func twoTooLargeBurstsKeepBothActions() async throws {
        let other = TempDir()
        let rig = try Rig(alsoWatching: [other.url.path], events: false)
        let landed = (1 ... 5).flatMap { [rig.land("a \($0).png"), rig.land("b \($0).png", in: other.url)] }
        rig.folders.received(landed)
        func actions() -> [ResultCard] { rig.harness.model.cards.filter { $0.noticeAction != nil } }
        #expect(await eventually { actions().count == 2 })
        rig.harness.model.notice("Paused", "Press again to resume.")
        #expect(actions().count == 2, "a plain notice leaves them")
        rig.folders.stop()
    }

    /// Two bursts in one folder: the newer notice takes the older one's place, and its action
    /// optimises the files of both; after a notice was closed, only the new burst's.
    @Test func twoTooLargeBurstsInOneFolderShareANotice() async throws {
        let rig = try Rig(events: false)
        func actions() -> [ResultCard] { rig.harness.model.cards.filter { $0.noticeAction != nil } }
        rig.folders.received((1 ... 5).map { rig.land("a \($0).png") })
        #expect(await eventually { actions().count == 1 })
        let first = try #require(actions().first)
        rig.folders.received((1 ... 5).map { rig.land("b \($0).png") })
        #expect(await eventually { actions().count == 1 && actions()[0].id != first.id }, "the newer notice took its place")
        let notice = try #require(actions().first)
        rig.harness.model.perform(.optimiseAnyway, on: notice)
        #expect(await eventually { rig.harness.requests.requests.count == 10 })
        #expect(actions().isEmpty)
        // A notice closed unanswered takes its files with it: the next one offers its own.
        rig.folders.received((1 ... 5).map { rig.land("c \($0).png") })
        #expect(await eventually { actions().count == 1 })
        rig.harness.model.dismiss(try #require(actions().first))
        rig.folders.received((1 ... 5).map { rig.land("d \($0).png") })
        #expect(await eventually { actions().count == 1 })
        rig.harness.model.perform(.optimiseAnyway, on: try #require(actions().first))
        #expect(await eventually { rig.harness.requests.requests.count == 15 })
        #expect(rig.harness.requests.requests.suffix(5).allSatisfy { $0.sources.allSatisfy { $0.lastPathComponent.hasPrefix("d ") } })
        rig.folders.stop()
    }

    /// A batch-sized burst shares one batch window, also in a pipeline's folder (as a drop on a
    /// preset zone does), and bursts that close together share it.
    @Test func burstsShareOneBatchAlsoInAPipelinesFolder() async throws {
        let piped = TempDir()
        let other = TempDir()
        let out = TempDir()
        let pipeline = Pipeline(
            name: "copy out", triggers: [.folder(piped.url.path)],
            sections: [PipelineSection(kind: .image, steps: [.copy(to: out.url.path)])]
        )
        // Jobs hold until cancelled: an instant engine finished the first burst's batch before
        // the second burst opened one.
        let rig = try Rig(pipelines: [pipeline], delay: .seconds(3600), alsoWatching: [other.url.path], events: false)
        let piping = (1 ... 4).map { piped.url.appendingPathComponent("p \($0).png") }
        for file in piping { try pngData().write(to: file, options: .atomic) }
        rig.folders.received(piping)
        #expect(await eventually { (try? FileManager.default.contentsOfDirectory(atPath: out.url.path).count) == 4 })
        #expect(rig.harness.model.batch?.rows.count == 4, "a pipeline burst shares one batch")
        #expect(rig.harness.model.cards.isEmpty)
        #expect(await eventually { rig.harness.model.batch?.isRunning == false })
        let landed = (1 ... 4).flatMap { [rig.land("a \($0).png"), rig.land("b \($0).png", in: other.url)] }
        rig.folders.received(landed)
        #expect(await eventually { rig.harness.model.batch?.rows.count == 8 }, "two bursts at once, one batch")
        rig.harness.model.batch?.cancelAll()
        rig.folders.stop()
    }

    /// "Show floating results" off: a batch-sized burst goes to Recent only, with no batch window.
    @Test func aBurstOpensNoBatchWithFloatingResultsOff() async throws {
        let rig = try Rig(events: false)
        try EsclopSettings.showFloatingResults.set(false, in: rig.harness.settings.store)
        let landed = (1 ... rig.harness.model.batchThreshold).map { rig.land("q \($0).png") }
        rig.folders.received(landed)
        #expect(await eventually { rig.harness.model.recent.count == landed.count })
        #expect(rig.harness.model.batch == nil && rig.harness.model.cards.isEmpty)
        rig.folders.stop()
    }

    @Test func savingAPipelineWithAFolderTriggerStartsWatchingIt() throws {
        let rig = try Rig()
        let other = TempDir()
        _ = try rig.store.save(Pipeline(name: "inbox", triggers: [.folder(other.url.path)], sections: [PipelineSection(steps: [.optimise()])]))
        rig.folders.refresh()
        #expect(rig.folders.targets.count == 2, "its own folder and the pipeline's")
        #expect(rig.harness.model.watchedFolderCount == 2)
        rig.folders.stop()
    }
}

/// P4: watching does not read inside a folder until a file lands, and a refusal is final until
/// the lists change.
@MainActor @Suite(.serialized) struct WatchedFoldersAccessTests {
    @Test func startingToWatchDoesNotReadInsideTheFolder() throws {
        let rig = try WatchedFoldersTests.Rig()
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: rig.folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: rig.folder.path) }
        rig.folders.refresh()
        #expect(rig.folders.statuses[WatchPlan.canonical(rig.folder.path)] == .watching, "only the folder itself is looked at")
        #expect(FolderStatus.check(rig.folder) == .unreadable, "the Settings row still finds out")
        rig.folders.stop()
    }

    @Test func aRefusalTakesTheFolderOutQuietly() async throws {
        let rig = try WatchedFoldersTests.Rig()
        // Landed while the folder's own stream is off. FSEvents still reports a write to a stream
        // that starts before it has handled that write, so a witness stream waits until it has;
        // after that the folder is unreadable, the stream skips a path it cannot see, and only
        // the calls below hand the file over.
        rig.folders.stop()
        let seen = Flag()
        let witness = FolderWatcher { files, _ in
            if files.contains(where: { $0.lastPathComponent == "shot.png" }) { seen.set() }
        }
        witness.start([rig.folder])
        let file = rig.land("shot.png")
        #expect(await eventually { seen.isSet })
        witness.stop()
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: rig.folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: rig.folder.path) }
        rig.folders.refresh()
        rig.folders.received([file])
        let folder = WatchPlan.canonical(rig.folder.path)
        #expect(rig.folders.denied == [folder])
        #expect(rig.folders.statuses[folder] == .unreadable)
        #expect(rig.harness.model.watchedFolderCount == 0)
        #expect(!rig.harness.model.cards.contains { if case .notice = $0.phase { return true } else { return false } }, "no notice")
        rig.folders.received([file])
        rig.folders.refresh()
        #expect(rig.folders.statuses[folder] == .unreadable, "no new attempt on a plain refresh")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: rig.folder.path)
        rig.folders.refresh(retryDenied: true)
        #expect(rig.folders.statuses[folder] == .watching, "the lists changed: it is tried again")
        // Watched again: a new file goes on, the refused one does not come back with it.
        let next = rig.land("next.png")
        #expect(await eventually { !rig.harness.requests.requests.isEmpty })
        #expect(rig.harness.requests.requests.flatMap(\.sources).map(\.lastPathComponent) == [next.lastPathComponent])
        rig.folders.stop()
    }

    /// What a workflow wrote is no new file while the copy for its upload is still being made;
    /// what someone saves over it then is.
    @Test(arguments: [false, true]) func aSlowCopyForTheUploadStartsNothingAgain(edited: Bool) async throws {
        let steps = try PipelineParser.parseSteps(#"copy(to: "export-%f.png")"#), inbox = TempDir()
        let rig = try WatchedFoldersTests.Rig(pipelines: [Pipeline(name: "Deliver", triggers: [.folder(inbox.url.path)], sections: [PipelineSection(kind: .image, steps: steps)])], events: false)
        defer { rig.folders.stop() }
        let model = rig.harness.model, uploader = UploadRulesTests.HeldUploader()
        uploader.answer()
        try EsclopSettings.uploadTargets.set(UploadTarget.encode([UploadTarget(name: "Fake", endpoint: "https://s3.example.invalid", bucket: "b")]), in: rig.harness.settings.store)
        try EsclopSettings.uploadAutomatically.set(["watchedFolder"], in: rig.harness.settings.store)
        model.uploader = uploader
        let copying = WorkGate(limit: 1)
        await copying.acquire()
        model.copyForUpload = { file, version in
            await copying.acquire()
            defer { Task { await copying.release() } }
            return await UploadCopy.make(of: file, version: version)
        }
        let source = inbox.png("source.png"), made = inbox.url.appendingPathComponent("export-source.png")
        rig.folders.received([source])
        try #require(await eventually { FileManager.default.fileExists(atPath: made.path) && !model.placed.isEmpty })
        // Longer than `writeProtection`: only the copy under way says whose file it is.
        model.recentlyWritten = [:]
        if edited { try (Data(contentsOf: source) + Data([0])).write(to: made, options: .atomic) }
        #expect(model.wasJustWritten(made) == !edited)
        if !edited { rig.folders.received([made]) }
        #expect(!rig.folders.inFlight.contains(made.resolvingSymlinksInPath().path))
        await copying.release()
        #expect(await eventually { rig.folders.inFlight.isEmpty && model.uploadsUnderWay.isEmpty && model.activeFiles == 0 })
        #expect(model.placed.isEmpty && model.wasJustWritten(made) == !edited)
        #expect(uploader.started == (edited ? [] : ["export-source.png"]))
    }

    @Test func permissionErrorsAreRecognised() {
        #expect(WatchedFolders.isDenied(CocoaError(.fileReadNoPermission)))
        #expect(WatchedFolders.isDenied(NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES))))
        #expect(WatchedFolders.isDenied(NSError(domain: NSCocoaErrorDomain, code: 260, userInfo: [NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(EPERM))])))
        #expect(!WatchedFolders.isDenied(CocoaError(.fileReadNoSuchFile)))
    }
}
