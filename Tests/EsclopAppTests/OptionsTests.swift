// SPDX-License-Identifier: GPL-3.0-or-later
//
// The options popover's logic: where a file came from, what it suggests, how a choice becomes a
// request, clipboard rules from the checkbox to the next copy, the size model and the crop editor.

import AppKit
import EsclopCore
import EsclopIPC
@testable import EsclopAppKit
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers

@Suite struct OriginClassifierTests {
    func signals(_ type: UTType, _ change: (inout OriginSignals) -> Void = { _ in }) -> OriginSignals {
        var signals = OriginSignals(inputType: type.identifier)
        signals.folder = "/tmp/someone/Downloads"
        signals.screenshotFolder = "/tmp/someone/Desktop"
        change(&signals)
        return signals
    }

    @Test func screenshots() {
        #expect(OriginClassifier.classify(signals(.png) { $0.screenshotMetadata = true }) == .screenshot)
        #expect(OriginClassifier.classify(signals(.png) { $0.sourceApp = "com.apple.screencaptureui" }) == .screenshot)
        #expect(OriginClassifier.classify(signals(.png) {
            $0.folder = "/tmp/someone/Desktop"
            $0.fileName = "Screenshot 2026-11-05 at 10.42"
        }) == .screenshot)
        // A PNG on the Desktop is not a screenshot by itself.
        #expect(OriginClassifier.classify(signals(.png) { $0.folder = "/tmp/someone/Desktop"; $0.fileName = "diagram" }) == .unknown)
    }

    @Test func photosNeverFromHEICAlone() {
        #expect(OriginClassifier.classify(signals(.heic)) == .unknown)
        #expect(OriginClassifier.classify(signals(.heic) { $0.sourceApp = "com.apple.Photos" }) == .photos)
        #expect(OriginClassifier.classify(signals(.heic) { $0.pasteboardTypes = ["com.apple.photos.object-reference.asset"] }) == .photos)
        #expect(OriginClassifier.classify(signals(.jpeg) { $0.folder = "/tmp/someone/Pictures/Photos Library.photoslibrary/originals/A" }) == .photos)
    }

    @Test func browsers() {
        #expect(OriginClassifier.classify(signals(.webP) { $0.sourceApp = "com.apple.Safari" }) == .browser)
        #expect(OriginClassifier.classify(signals(.png) { $0.pasteboardTypes = ["public.png", "org.chromium.source-url"] }) == .browser)
        #expect(OriginClassifier.classify(signals(.jpeg) { $0.downloadedFromWeb = true }) == .browser)
    }

    @Test func graphicsAndAnimations() {
        #expect(OriginClassifier.classify(signals(.png) { $0.hasAlpha = true; $0.flatColour = true }) == .graphic)
        #expect(OriginClassifier.classify(signals(.png) { $0.hasAlpha = true }) == .unknown, "a photo with alpha is not a graphic")
        #expect(OriginClassifier.classify(signals(.gif) { $0.frameCount = 12 }) == .animatedGIF)
        #expect(OriginClassifier.classify(signals(.gif)) == .unknown)
    }

    @Test func recordingsDocumentsAndMemos() {
        #expect(OriginClassifier.classify(signals(.quickTimeMovie) { $0.fileName = "Screen Recording 2026-11-05 at 10.42" }) == .screenRecording)
        #expect(OriginClassifier.classify(signals(.quickTimeMovie) { $0.fileName = "Gravació de pantalla 2026-11-05" }) == .screenRecording)
        #expect(OriginClassifier.classify(signals(.quickTimeMovie) { $0.folder = "/tmp/someone/Desktop" }) == .screenRecording)
        #expect(OriginClassifier.classify(signals(.mpeg4Movie)) == .unknown)
        #expect(OriginClassifier.classify(signals(.pdf) { $0.pdfCreator = "Pages macOS Version 15.0 (Build 24A335) Quartz PDFContext" }) == .pdfExport)
        #expect(OriginClassifier.classify(signals(.pdf) { $0.pdfCreator = "ScanSnap Manager" }) == .unknown, "a scan is not an export")
        #expect(OriginClassifier.classify(signals(.mpeg4Audio) { $0.sourceApp = "com.apple.VoiceMemos" }) == .voiceMemo)
        #expect(OriginClassifier.classify(signals(.mpeg4Audio) { $0.audioEncoder = "com.apple.VoiceMemos (iPhone Version 18.0)" }) == .voiceMemo)
        #expect(OriginClassifier.classify(signals(.mpeg4Audio)) == .unknown)
    }

    @Test func readsTheScreenshotMarkFromAFile() async throws {
        let temp = TempDir()
        let file = temp.url.appendingPathComponent("copied.png")
        try screenshotPNG().write(to: file)
        let read = await OriginSignals.read(file, sourceApp: "com.example.editor", pasteboardTypes: ["public.png"])
        #expect(read.screenshotMetadata)
        #expect(read.inputType == UTType.png.identifier)
        #expect(OriginClassifier.classify(read) == .screenshot)
    }
}

@Suite struct SuggestionTests {
    let en = Locale(identifier: "en")
    let ca = Locale(identifier: "ca")

    @Test func followsTheOriginTable() {
        #expect(Suggestion.choice(for: .screenshot, input: .png) == OptimiseChoice(format: .png, stripMetadata: true))
        #expect(Suggestion.choice(for: .photos, input: .heic).format == .jpeg)
        #expect(Suggestion.choice(for: .photos, input: .jpeg).format == nil)
        #expect(Suggestion.choice(for: .browser, input: .webp).format == .webp)
        #expect(Suggestion.choice(for: .graphic, input: .png).format == .png)
        #expect(Suggestion.choice(for: .animatedGIF, input: .gif).format == .webp)
        let recording = Suggestion.choice(for: .screenRecording, input: .mov)
        #expect(recording.format == .hevc && recording.fps == 30 && recording.stripMetadata == true)
        #expect(Suggestion.choice(for: .pdfExport, input: .pdf).pdfDPI == 150)
        let memo = Suggestion.choice(for: .voiceMemo, input: .m4a)
        #expect(memo.format == .aac && memo.audioBitrate == 96 && memo.loudness == -16)
        #expect(Suggestion.choice(for: .unknown, input: .png) == .standard, "unknown origin keeps the defaults")
    }

    @Test func summariesInEnglishAndCatalan() {
        let shot = Suggestion.choice(for: .screenshot, input: .png)
        #expect(shot.summary(input: .png, locale: en) == "PNG\u{00A0}· Adaptive\u{00A0}· strip metadata")
        #expect(shot.summary(input: .png, locale: ca) == "PNG\u{00A0}· Adaptativa\u{00A0}· sense metadades")
        #expect(Suggestion.choice(for: .screenRecording, input: .mov).summary(input: .mov, locale: en) == "HEVC\u{00A0}· 30 fps\u{00A0}· strip metadata")
        #expect(Suggestion.choice(for: .pdfExport, input: .pdf).summary(input: .pdf, locale: ca) == "PDF\u{00A0}· 150 DPI\u{00A0}· conserva el text")
        #expect(Suggestion.choice(for: .voiceMemo, input: .m4a).summary(input: .m4a, locale: en) == "AAC\u{00A0}· 96 kbps\u{00A0}· −16\u{00A0}LUFS")
        #expect(Suggestion.choice(for: .photos, input: .heic).summary(input: .heic, note: "strip location", locale: en) == "JPEG\u{00A0}· Adaptive\u{00A0}· strip location")
    }

    @Test func choicesBecomeRequests() {
        var request = OptimisationRequest(sources: [], origin: .clipboard)
        OptimiseChoice(compression: .lossless).apply(to: &request)
        #expect(request.quality == CompressionQuality(tier: .custom, factor: 0))
        OptimiseChoice(compression: .aggressive).apply(to: &request)
        #expect(request.quality == .aggressive)
        OptimiseChoice(format: .webp, quality: 82).apply(to: &request)
        #expect(request.format == .webp)
        #expect(request.quality == CompressionQuality(tier: .custom, factor: 18), "the slider runs the other way from the factor")
        #expect(OptimiseChoice.quality(for: .adaptive) == 70)
        OptimiseChoice(format: .hevc, stripMetadata: true, fps: 30).apply(to: &request)
        #expect(request.fpsCap == 30 && request.stripMetadata == true && request.format == .hevc)
    }
}

@MainActor
@Suite struct ClipboardRuleTests {
    let en = Locale(identifier: "en")
    let ca = Locale(identifier: "ca")

    @Test func storedByOriginAndInputFormat() throws {
        let settings = TestSettings()
        let rules = ClipboardRules(settings: settings.store)
        let webp = ClipboardRule(origin: .screenshot, inputType: UTType.png.identifier, choice: OptimiseChoice(format: .webp))
        try rules.save(webp)
        try rules.save(ClipboardRule(origin: .photos, inputType: UTType.heic.identifier, choice: OptimiseChoice(format: .jpeg)))
        #expect(rules.rule(origin: .screenshot, inputType: UTType.png.identifier) == webp)
        #expect(rules.rule(origin: .browser, inputType: UTType.png.identifier) == nil, "another origin is another rule")
        // The same key replaces the rule.
        try rules.save(ClipboardRule(origin: .screenshot, inputType: UTType.png.identifier, choice: OptimiseChoice(format: .avif)))
        #expect(rules.all.count == 2)
        #expect(rules.rule(origin: .screenshot, inputType: UTType.png.identifier)?.choice.format == .avif)
        try rules.delete(origin: .screenshot, inputType: UTType.png.identifier)
        #expect(rules.all.map(\.origin) == [.photos])
        // They live in the registry, readable by the CLI.
        #expect(EsclopSettings.clipboardRules.value(in: settings.store).first?.contains("\"origin\":\"photos\"") == true)
    }

    @Test func copyInBothLanguages() {
        let png = UTType.png.identifier
        #expect(ClipboardRule.checkboxTitle(origin: .screenshot, inputType: png, locale: en) == "Always apply to PNG screenshots")
        #expect(ClipboardRule.checkboxTitle(origin: .screenshot, inputType: png, locale: ca) == "Aplica-ho sempre a les captures de pantalla PNG")
        #expect(ClipboardRule.checkboxTitle(origin: .photos, inputType: UTType.heic.identifier, locale: ca) == "Aplica-ho sempre a les fotos HEIC")
        let rule = ClipboardRule(origin: .screenshot, inputType: png, choice: OptimiseChoice(format: .webp))
        #expect(rule.tooltip(locale: en) == "Rule: PNG screenshots → WebP\u{00A0}· Adaptive")
        #expect(rule.promise(locale: ca) == "Les properes captures PNG es convertiran a WebP\u{00A0}· Adaptativa")
    }

    @Test func aRuleAppliesToTheNextScreenshotUntilUnticked() async throws {
        let harness = Harness()
        try EsclopSettings.autoCopyToClipboard.set(false, in: harness.settings.store)

        harness.model.handleClipboard(harness.copy(image: screenshotPNG(), app: "com.example.editor"))
        #expect(await eventually { harness.model.cards.first?.result != nil })
        let first = try #require(harness.model.cards.first)
        #expect(first.fileOrigin == .screenshot)
        #expect(first.inputType == UTType.png.identifier)
        #expect(first.appliedRule == nil)
        #expect(harness.requests.requests.last?.format == nil, "no rule yet: the default")

        // Convert from the popover, then tick "Always apply to PNG screenshots".
        harness.model.apply(OptimiseChoice(format: .webp), to: first)
        #expect(await eventually { harness.requests.requests.count == 2 && first.result != nil })
        harness.model.setRule(true, for: first)
        #expect(first.appliedRule?.choice.format == .webp)

        harness.model.handleClipboard(harness.copy(image: screenshotPNG(), app: "com.example.editor"))
        #expect(await eventually { harness.model.cards.count == 2 && harness.model.cards.last?.result != nil })
        let second = try #require(harness.model.cards.last)
        #expect(harness.requests.requests.last?.format == .webp, "the rule chose WebP")
        #expect(second.appliedRule?.choice.format == .webp, "the capsule shows the rule glyph")

        // Unticking deletes the rule; the next copy gets the default again.
        harness.model.setRule(false, for: second)
        #expect(harness.model.rules.all.isEmpty)
        harness.model.handleClipboard(harness.copy(image: screenshotPNG(), app: "com.example.editor"))
        #expect(await eventually { harness.model.cards.count == 3 && harness.model.cards.last?.result != nil })
        #expect(harness.requests.requests.last?.format == nil)
        #expect(harness.model.cards.last?.appliedRule == nil)
    }

    @Test func choosingInThePopoverKeepsTheCard() async throws {
        let harness = Harness()
        _ = await harness.model.run(harness.job(harness.temp.file("a.png", bytes: 100_000)))
        let card = try #require(harness.model.cards.first)
        card.machine.setMenuOpen(true, at: Date())
        harness.model.apply(OptimiseChoice(compression: .aggressive), to: card)
        #expect(await eventually { harness.requests.requests.count == 2 && card.result != nil })
        #expect(harness.model.cards.map(\.id) == [card.id], "the popover keeps its anchor")
        #expect(harness.requests.requests.last?.quality == .aggressive)
        #expect(card.machine.showsHoverButtons, "the row stays while the popover is open")
        harness.model.fit(card, under: 20_000)
        #expect(await eventually { harness.requests.requests.count == 3 && card.result != nil })
        harness.model.crop(card, to: CropSize(rect: CropRect(x: 0, y: 0, width: 10, height: 10)))
        #expect(await eventually { harness.requests.requests.count == 4 && card.result != nil })
        #expect(harness.requests.requests.last?.crop?.rect == CropRect(x: 0, y: 0, width: 10, height: 10))
        #expect(harness.requests.requests.last?.quality == .aggressive, "size changes keep the choice")
    }

    /// The card's buttons follow where the file came from: a copied screenshot goes back to the
    /// clipboard, any other file is found in Finder. Undo only while a backup exists; "…" always.
    @Test func theCardsButtonsFollowWhereTheFileCameFrom() async throws {
        let harness = Harness()
        _ = await harness.model.run(harness.job(harness.temp.file("a.png", bytes: 100_000), origin: .clipboard))
        _ = await harness.model.run(harness.job(harness.temp.file("b.png", bytes: 100_000), origin: .dropZone))
        let copied = try #require(harness.model.cards.first { $0.origin == .clipboard })
        let dropped = try #require(harness.model.cards.first { $0.origin == .dropZone })
        let undo: [CardPresentation.Action] = copied.result?.backup != nil ? [.undo] : []
        #expect(copied.presentation.tools == [.copy] + undo + [.more])
        #expect(dropped.presentation.tools == [.reveal] + undo + [.more])
        #expect(CardPresentation.tools(copied: false, undo: false) == [.reveal, .more], "no Undo without a backup")
        #expect(Set(dropped.presentation.actions).count == dropped.presentation.actions.count, "each action once")
    }
}

/// The popover does what it shows (release hillclimb HC-07).
@MainActor
@Suite struct PopoverTruthTests {
    /// Save As onto the file itself used to delete it; onto another file, a failed copy left
    /// nothing. Now the copy is whole before it replaces anything.
    @Test func saveAsNeverLosesAFile() throws {
        let temp = TempDir()
        let file = temp.file("a.png", bytes: 1000)
        try AppModel.saveCopy(of: file, to: file)
        #expect(AppModel.size(of: file) == 1000, "saving a file onto itself leaves it")
        let other = temp.file("b.png", bytes: 50)
        try AppModel.saveCopy(of: file, to: other)
        #expect(AppModel.size(of: other) == 1000, "Replace puts the copy in its place")
        let fresh = temp.url.appendingPathComponent("c.png")
        try AppModel.saveCopy(of: file, to: fresh)
        #expect(AppModel.size(of: fresh) == 1000)
        #expect(throws: (any Error).self) { try AppModel.saveCopy(of: temp.url.appendingPathComponent("gone.png"), to: other) }
        #expect(AppModel.size(of: other) == 1000, "a failed copy replaces nothing")
        let names = try FileManager.default.contentsOfDirectory(atPath: temp.url.path)
        #expect(!names.contains { $0.hasPrefix(".") }, "no staging copy is left")
    }

    /// ⌥ on a format tile reads the original from the backup and writes beside the file shown.
    @Test func keepBothLandsBesideTheFile() async throws {
        let harness = Harness()
        let file = harness.temp.file("a.png", bytes: 100_000)
        _ = await harness.model.run(harness.job(file))
        let card = try #require(harness.model.cards.first)
        let backup = try #require(card.result?.backup)
        harness.model.convertKeepingBoth(card, to: .webp)
        #expect(await eventually { harness.requests.requests.count == 2 })
        let request = try #require(harness.requests.requests.last)
        #expect(request.sources == [backup], "from the original")
        // A conversion keeps the plain name under the default template.
        let beside = file.deletingLastPathComponent().appendingPathComponent(file.deletingPathExtension().lastPathComponent + ".webp")
        #expect(request.location == .path(beside.path), "beside the file, not in the backups folder")
    }

    /// After another choice the ticked box still describes the stored rule, not the new choice.
    @Test func theRuleLineSaysWhatTheStoredRuleDoes() async throws {
        let harness = Harness()
        try EsclopSettings.autoCopyToClipboard.set(false, in: harness.settings.store)
        harness.model.handleClipboard(harness.copy(image: screenshotPNG(), app: "com.example.editor"))
        #expect(await eventually { harness.model.cards.first?.result != nil })
        let card = try #require(harness.model.cards.first)
        harness.model.apply(OptimiseChoice(format: .webp), to: card)
        #expect(await eventually { harness.requests.requests.count == 2 && card.result != nil })
        harness.model.setRule(true, for: card)
        harness.model.apply(OptimiseChoice(format: .avif), to: card)
        #expect(await eventually { harness.requests.requests.count == 3 && card.result != nil })
        let options = OptionsModel(card: card, app: harness.model)
        #expect(options.ruleOn)
        #expect(options.rule?.choice.format == .webp, "the box promises the rule that is stored")
        #expect(harness.model.rules.all.map(\.choice.format) == [.webp])
        // "Use this from now on" stores the card's choice in its place.
        #expect(options.ruleDiffers)
        options.useChoiceAsRule()
        #expect(harness.model.rules.all.map(\.choice.format) == [.avif])
        #expect(!options.ruleDiffers)
    }

    /// A format tile clears the chosen quality; the slider goes back with it.
    @Test func aFormatResetsTheQualitySlider() async throws {
        let harness = Harness()
        _ = await harness.model.run(harness.job(harness.temp.file("a.png", bytes: 100_000)))
        let card = try #require(harness.model.cards.first)
        let options = OptionsModel(card: card, app: harness.model)
        options.quality = 40
        options.commitQuality()
        #expect(await eventually { harness.requests.requests.count == 2 && card.result != nil })
        #expect(card.choice.quality == 40)
        options.choose(format: .webp, keepBoth: false)
        #expect(options.quality == Double(OptimiseChoice.quality(for: card.choice.compression)))
        #expect(options.quality != 40)
    }

    /// Closed while the card works, the popover still stops its estimates: the card has no original then.
    @Test func closingWhileTheCardWorksStopsTheEstimates() async throws {
        // Far longer than the test: only a stop ends the estimate.
        let harness = Harness(delay: .seconds(600))
        let file = harness.temp.file("a.png", bytes: 100_000)
        let result = OptimisationResult(source: file, output: file, kind: .image, bytesBefore: 100_000, bytesAfter: 40_000, startedAt: Date(), finishedAt: Date())
        let card = ResultCard(jobID: result.id, source: file, origin: .dropZone, bytesBefore: 100_000, phase: .done(result))
        let options = OptionsModel(card: card, app: harness.model)
        let load = Task { await options.load(EstimateRequest(choice: OptimiseChoice(format: .webp))) }
        #expect(await eventually { harness.requests.requests.count == 1 })
        card.phase = .working(fraction: 0)
        try #require(options.original == nil)
        options.disappear()
        await load.value
        #expect(options.estimate(EstimateRequest(choice: OptimiseChoice(format: .webp))) == nil, "stopped, not finished")
    }

    /// A re-run that fails closes the popover: a failed card has no "…", and its Retry shows.
    @Test func aFailedRunClosesThePopover() async throws {
        let harness = Harness(failure: .toolMissing("ffmpeg"))
        let file = harness.temp.file("a.png", bytes: 100_000)
        let result = OptimisationResult(source: file, output: file, kind: .image, bytesBefore: 100_000, bytesAfter: 40_000, startedAt: Date(), finishedAt: Date())
        let card = ResultCard(jobID: result.id, source: file, origin: .dropZone, bytesBefore: 100_000, phase: .done(result))
        harness.model.add(card)
        harness.model.openOptions(card)
        #expect(card.machine.menuOpen)
        harness.model.apply(OptimiseChoice(format: .webp), to: card)
        #expect(await eventually { if case .failed = card.phase { return !card.machine.menuOpen } else { return false } })
    }

    /// After Fit or Crop the scale is still 1, but Original must run the original again.
    @Test func originalAfterACropRunsTheOriginal() async throws {
        let harness = Harness()
        _ = await harness.model.run(harness.job(harness.temp.file("a.png", bytes: 100_000)))
        let card = try #require(harness.model.cards.first)
        harness.model.crop(card, to: CropSize(rect: CropRect(x: 0, y: 0, width: 10, height: 10)))
        #expect(await eventually { harness.requests.requests.count == 2 && card.result != nil })
        let options = OptionsModel(card: card, app: harness.model)
        #expect(!options.isCurrent(1), "Original is not the chosen tile after a crop")
        options.scale(to: 1)
        #expect(await eventually { harness.requests.requests.count == 3 && card.result != nil })
        let request = try #require(harness.requests.requests.last)
        #expect(request.crop == nil && request.downscale == nil)
        #expect(options.isCurrent(1))
        options.scale(to: 1)
        #expect(harness.requests.requests.count == 3, "the original again runs nothing")
        options.scale(to: 0.5)
        #expect(await eventually { harness.requests.requests.count == 4 && card.result != nil })
        #expect(options.isCurrent(0.5))
    }
}

/// The Crop tab's Smart framing, saved sizes and paper and device shapes (HC-37, K1).
@MainActor
@Suite struct CropTabTests {
    final class Asked: @unchecked Sendable { var urls: [URL] = [] }

    func options(_ harness: Harness) -> (OptionsModel, URL) {
        let file = harness.temp.png("photo.png")
        let result = OptimisationResult(source: file, output: file, kind: .image, bytesBefore: 1000, bytesAfter: 900, startedAt: Date(), finishedAt: Date())
        let card = ResultCard(jobID: result.id, source: file, origin: .dropZone, bytesBefore: 1000, phase: .done(result))
        harness.model.add(card)
        let options = OptionsModel(card: card, app: harness.model)
        options.facts = FileFacts(width: 3000, height: 2000)
        return (options, file)
    }

    /// A paper size or device takes the picture's orientation ("iPad" on a landscape screenshot
    /// was a 1329 × 1912 strip); Turn the frame swaps it, and the ratios have portrait twins.
    @Test func shapesFollowThePicturesOrientation() throws {
        let harness = Harness()
        let (options, _) = options(harness)
        options.startCrop(preset: "iPad")
        var rect = try #require(options.crop?.rect)
        #expect(rect.height == 2000 && abs(rect.width - 2000 * 2360 / 1640) <= 0.5, "landscape, as the picture")
        options.rotateCrop()
        rect = try #require(options.crop?.rect)
        #expect(rect.height == 2000 && abs(rect.width - 2000 * 1640 / 2360) <= 0.5, "turned to portrait")
        options.crop = nil
        options.facts = FileFacts(width: 2000, height: 3000)
        options.startCrop(preset: "iPad")
        #expect(options.crop?.aspect == .preset("iPad"), "portrait, as the picture")

        #expect(CropAspect.presets.contains(.ratio(3, 4)) && CropAspect.presets.contains(.ratio(2, 3)))
        options.startCrop(aspect: .ratio(16, 9))
        options.rotateCrop()
        #expect(options.crop?.aspect == .ratio(9, 16))
        options.startCrop(aspect: .ratio(1, 1))
        #expect(!CropAspect.ratio(1, 1).rotates && !CropAspect.free.rotates)
    }

    /// Smart asks the engine's smart crop where the subject is, on the original, and puts the
    /// frame there; Centre puts it back in the middle.
    @Test func smartFramingUsesTheEnginesSubject() async throws {
        let harness = Harness()
        let (options, file) = options(harness)
        let asked = Asked()
        options.findFocus = { url in
            asked.urls.append(url)
            return CGPoint(x: 0.95, y: 0.5)
        }
        #expect(options.offersFraming)
        options.startCrop(aspect: .ratio(1, 1))
        #expect(options.crop?.rect == CGRect(x: 500, y: 0, width: 2000, height: 2000))
        await options.setFraming(.smart)
        #expect(asked.urls == [file])
        #expect(options.crop?.rect == CGRect(x: 1000, y: 0, width: 2000, height: 2000), "on the subject, inside the picture")
        options.startCrop(aspect: .preset("iPad"))
        #expect(options.crop?.rect.maxX == 3000, "a new shape lands on the subject too")
        await options.setFraming(.centre)
        #expect(options.crop.map { abs($0.rect.midX - 1500) <= 1 } == true)
        await options.setFraming(.smart)
        #expect(asked.urls.count == 1, "Vision looks once per popover")
        #expect(options.crop?.cropSize?.rect != nil, "the engine cuts the frame that is shown")
        // A frame resized by hand keeps its size when it moves; a typed size lands on the subject.
        options.crop?.drag(.bottomLeft, by: CGSize(width: 400, height: -400))
        let size = try #require(options.crop?.rect.size)
        await options.setFraming(.centre)
        #expect(options.crop?.rect.size == size)
        await options.setFraming(.smart)
        options.setSize(width: 1080, height: 1080)
        #expect(options.crop?.rect.maxX == 3000 && options.crop?.typed?.width == 1080)
    }

    /// Smart that finds nothing goes back to Centre and does not ask again.
    @Test func smartThatFindsNothingFallsBackToCentre() async {
        let harness = Harness()
        let (options, _) = options(harness)
        let asked = Asked()
        options.findFocus = { url in
            asked.urls.append(url)
            return nil
        }
        await options.setFraming(.smart)
        await options.setFraming(.smart)
        #expect(options.framing == .centre && asked.urls.count == 1)
    }

    /// Pages as Images writes every page into "<name> pages" beside the PDF, through the one
    /// page exporter (which optimises each page), and shows a card that stands for the folder.
    @Test func pagesAsImagesShowsTheirFolder() async throws {
        let harness = Harness()
        let pdf = harness.temp.url.appendingPathComponent("Dossier.pdf")
        var box = CGRect(x: 0, y: 0, width: 200, height: 300)
        let context = try #require(CGContext(pdf as CFURL, mediaBox: &box, nil))
        for shade in [0.2, 0.6] {
            context.beginPDFPage(nil)
            context.setFillColor(CGColor(red: shade, green: 0.4, blue: 0.8, alpha: 1))
            context.fill(CGRect(x: 20, y: 20, width: 160, height: 260))
            context.endPDFPage()
        }
        context.closePDF()
        let result = OptimisationResult(source: pdf, output: pdf, kind: .pdf, bytesBefore: 1000, bytesAfter: 900, startedAt: Date(), finishedAt: Date())
        let card = ResultCard(jobID: result.id, source: pdf, origin: .dropZone, bytesBefore: 1000, phase: .done(result))
        harness.model.add(card)
        harness.model.perform(.pagesAsImages, on: card)
        #expect(await eventually { harness.model.cards.contains { $0.pages == 2 } })
        let pages = try #require(harness.model.cards.first { $0.pages != nil })
        let folder = harness.temp.url.appendingPathComponent("Dossier pages", isDirectory: true)
        #expect(pages.shownFile.standardizedFileURL.path == folder.standardizedFileURL.path)
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
        #expect(names == ["Dossier-1.png", "Dossier-2.png"])
        #expect(pages.presentation.capsule == .status(symbol: "photo.on.rectangle.angled", text: "2 pages · \(Figures.bytes(pages.result?.bytesAfter ?? 0))"))
        // Again: a folder of its own, so its Trash never takes the first export.
        harness.model.perform(.pagesAsImages, on: card)
        #expect(await eventually { harness.model.cards.filter { $0.pages != nil }.count == 2 })
        let again = try #require(harness.model.cards.last { $0.pages != nil })
        #expect(again.shownFile.lastPathComponent == "Dossier pages 2")
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).count == 2)
    }

    /// An export that fails takes back its folder, unless someone put a file in it.
    @Test(arguments: [true, false]) func aFailedExportDeletesNothingElse(shared: Bool) async throws {
        let harness = Harness()
        let pdf = harness.temp.file("doc.pdf")
        let card = ResultCard(jobID: UUID(), source: pdf, origin: .app, bytesBefore: 1000, phase: .unchanged(bytes: 1000))
        harness.model.exportPages(card)
        let folder = harness.temp.url.appendingPathComponent("doc pages", isDirectory: true)
        let mine = folder.appendingPathComponent("keep.txt")
        if shared { try Data("mine".utf8).write(to: mine) }
        #expect(await eventually { !harness.model.cards.contains { $0.isWorking } })
        #expect(FileManager.default.fileExists(atPath: folder.path) == shared)
        #expect(FileManager.default.fileExists(atPath: mine.path) == shared)
    }

    /// A typed size is kept for next time: five at most, newest first, in one setting.
    @Test func typedSizesAreSavedNewestFirst() {
        let harness = Harness()
        let (options, _) = options(harness)
        for width in [100, 200, 300, 400, 500, 600] {
            options.startCrop(aspect: .free)
            options.setSize(width: width, height: 100)
            options.applyCrop()
        }
        options.startCrop(aspect: .ratio(4, 3))
        options.applyCrop()
        #expect(EsclopSettings.cropSizes.value(in: harness.settings.store) == ["600x100", "500x100", "400x100", "300x100", "200x100"])
        options.useSavedSize(width: 300, height: 100)
        options.applyCrop()
        #expect(options.savedSizes.map(\.width) == [300, 600, 500, 400, 200], "used again, it comes first")
        #expect(options.crop?.typed?.width == 300 && options.crop?.outputWidth == 300 && options.crop?.outputHeight == 100)
        // Larger than the picture: saved as typed, the crop itself never enlarges.
        options.setSize(width: 6000, height: 4000)
        options.applyCrop()
        #expect(EsclopSettings.cropSizes.value(in: harness.settings.store).first == "6000x4000")
        #expect(options.crop?.outputWidth == 3000)
    }
}

@Suite struct SizeModelTests {
    let recording = MediaFacts(width: 2880, height: 1800, fps: 60, duration: 40, hasAudio: false)

    @Test func videoFollowsCodecScaleAndFrameRate() {
        let h264 = SizeModel.video(recording, EstimateRequest(choice: .standard), input: .mov)
        let hevc = SizeModel.video(recording, EstimateRequest(choice: OptimiseChoice(format: .hevc)), input: .mov)
        let half = SizeModel.video(recording, EstimateRequest(choice: .standard, downscale: 0.5), input: .mov)
        let thirty = SizeModel.video(recording, EstimateRequest(choice: OptimiseChoice(fps: 30)), input: .mov)
        #expect(hevc < h264)
        #expect(abs(half / h264 - 0.25) < 0.001, "half the side, a quarter of the pixels")
        #expect(abs(thirty / h264 - 0.5) < 0.001)
        let aggressive = SizeModel.video(recording, EstimateRequest(choice: OptimiseChoice(compression: .aggressive)), input: .mov)
        #expect(aggressive < h264)
    }

    @Test func calibratesByTheResultAlreadyMade() {
        // The model said 100 for the current choice and the real file is 80: other choices scale by 0.8.
        #expect(SizeModel.calibrated(50, model: 100, actual: 80) == 40)
        #expect(SizeModel.calibrated(50, model: nil, actual: nil) == 50)
        #expect(SizeModel.calibrated(50, model: 100, actual: 10_000) == 200, "the correction is bounded")
    }

    @Test func audioIsBitrateTimesDuration() {
        let memo = MediaFacts(width: 0, height: 0, fps: 0, duration: 522, hasAudio: true)
        let bytes = SizeModel.audio(memo, EstimateRequest(choice: OptimiseChoice(format: .aac, audioBitrate: 96)), input: .m4a)
        #expect(Int(bytes) == 96 * 1000 / 8 * 522)
    }
}

@Suite struct CropGeometryTests {
    @Test func aspectPresetsCentreTheLargestRectangle() {
        var crop = CropGeometry(imageWidth: 400, imageHeight: 300)
        #expect(crop.cropSize == nil, "the whole picture changes nothing")
        crop.setAspect(.ratio(1, 1))
        #expect(crop.rect == CGRect(x: 50, y: 0, width: 300, height: 300))
        crop.setAspect(.ratio(16, 9))
        #expect(crop.rect.width == 400 && crop.rect.height == 225)
        #expect(crop.cropSize?.rect == CropRect(x: 0, y: 38, width: 400, height: 225))
    }

    @Test func freeCropDragsEachSideAndStaysInside() {
        var crop = CropGeometry(imageWidth: 400, imageHeight: 300)
        crop.drag(.topLeft, by: CGSize(width: 40, height: 30))
        #expect(crop.rect == CGRect(x: 40, y: 30, width: 360, height: 270))
        crop.drag(.right, by: CGSize(width: -60, height: 0))
        #expect(crop.rect.maxX == 340)
        crop.move(by: CGSize(width: 500, height: 500))
        #expect(crop.rect.maxX == 400 && crop.rect.maxY == 300, "moving never leaves the picture")
        crop.drag(.left, by: CGSize(width: 1000, height: 0))
        #expect(crop.rect.width == CropGeometry.minimum)
    }

    @Test func aLockedAspectSurvivesDragging() {
        var crop = CropGeometry(imageWidth: 400, imageHeight: 300)
        crop.setAspect(.ratio(1, 1))
        crop.drag(.bottomRight, by: CGSize(width: -100, height: -20))
        #expect(crop.rect.width == crop.rect.height)
        #expect(crop.rect.minX == 50 && crop.rect.minY == 0, "the opposite corner stays put")
    }

    /// Paper and device shapes are the list `esclop pdf crop` takes, portrait, by name.
    @Test func paperAndDeviceShapesComeFromTheCLIList() {
        #expect(AspectRatio.presets.map(\.name) == AspectRatio.paperSizes.map(\.name) + AspectRatio.devices.map(\.name))
        for preset in AspectRatio.presets {
            #expect(CropAspect.preset(preset.name).value == preset.width / preset.height)
        }
        var crop = CropGeometry(imageWidth: 3000, imageHeight: 2000)
        crop.setAspect(.preset("A4"))
        #expect(crop.rect.height == 2000 && abs(crop.rect.width - 2000 * 210 / 297) <= 0.5)
        crop.setAspect(.ratio(1, 1), focus: CGPoint(x: 0, y: 0))
        #expect(crop.rect == CGRect(x: 0, y: 0, width: 2000, height: 2000), "a focus at the edge keeps the frame inside")
    }

    @Test func typedSizeLocksTheShapeAndScales() {
        var crop = CropGeometry(imageWidth: 400, imageHeight: 300)
        crop.setOutput(width: 200, height: 100)
        #expect(crop.aspect == .ratio(2, 1))
        #expect(crop.rect.width / crop.rect.height == 2)
        #expect(crop.outputWidth == 200 && crop.outputHeight == 100)
        #expect(crop.cropSize?.width == 200)
    }
}

@Suite struct LocalisationTests {
    let ca = Locale(identifier: "ca_ES")

    @Test func catalanComesFromTheCatalog() {
        #expect(Strings.text("Undo", locale: ca) == "Desfés")
        #expect(Strings.text("Format and options", locale: ca) == "Format i opcions")
        #expect(Strings.text("Undo", locale: Locale(identifier: "en")) == "Undo")
        #expect(Strings.text("Undo", locale: Locale(identifier: "de")) == "Undo", "no translation: the English base")
    }

    /// Every literal the app looks up has a Catalan translation in the catalog.
    @Test func everyKeyIsTranslated() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let sources = root.appendingPathComponent("Sources/EsclopAppKit")
        let catalogData = try Data(contentsOf: sources.appendingPathComponent("Resources/Localizable.xcstrings"))
        let catalog = try #require(try JSONSerialization.jsonObject(with: catalogData) as? [String: Any])
        let strings = try #require(catalog["strings"] as? [String: Any])
        let pattern = try NSRegularExpression(pattern: #"Strings\.(?:text|format)\("((?:[^"\\]|\\.)*)""#)
        var missing: [String] = []
        var checked = 0
        let files = FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL } ?? []
        for file in files where file.pathExtension == "swift" {
            let text = try String(contentsOf: file, encoding: .utf8)
            for match in pattern.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                guard let range = Range(match.range(at: 1), in: text) else { continue }
                let key = String(text[range])
                if key.contains("\\(") { continue }
                checked += 1
                let entry = strings[key] as? [String: Any]
                let ca = (entry?["localizations"] as? [String: Any])?["ca"]
                if ca == nil { missing.append(key) }
            }
        }
        #expect(checked > 80, "the scan found the app's strings")
        #expect(missing.isEmpty, "untranslated: \(missing)")
    }

    /// KeyboardShortcuts ships no Catalan, so Scripts/bundle-app.sh lays ours into its bundle:
    /// every key the package has, so Settings never shows "Record Shortcut" in Catalan.
    @Test func theShortcutRecorderHasCatalan() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let ours = try #require(NSDictionary(contentsOf: root.appending(path: "assets/KeyboardShortcuts/ca.lproj/Localizable.strings")) as? [String: String])
        let package = try #require(Bundle(url: Bundle.module.bundleURL.deletingLastPathComponent().appending(path: "KeyboardShortcuts_KeyboardShortcuts.bundle")))
        let english = try #require(package.url(forResource: "Localizable", withExtension: "strings", subdirectory: nil, localization: "en"))
        let keys = try #require(NSDictionary(contentsOf: english) as? [String: String]).keys
        #expect(Set(ours.keys) == Set(keys))
        #expect(!package.localizations.contains("ca"), "the package has Catalan of its own: remove ours and its step in bundle-app.sh")
    }

    @Test func announcementInCatalan() {
        let result = OptimisationResult(
            source: URL(fileURLWithPath: "/tmp/a.png"), output: URL(fileURLWithPath: "/tmp/a.png"), kind: .image,
            bytesBefore: 2_448_000, bytesAfter: 612_000, startedAt: Date(), finishedAt: Date()
        )
        #expect(CardPresentation.announcement(for: result, locale: ca) == "Optimitzat, 612\u{00A0}kB, 75\u{00A0}% més petit")
    }
}

/// A PNG carrying the EXIF comment macOS puts on screenshots.
func screenshotPNG() -> Data {
    let data = NSMutableData()
    let source = CGImageSourceCreateWithData(pngData() as CFData, nil)!
    let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)!
    let exif: [CFString: Any] = [kCGImagePropertyExifUserComment: "Screenshot"]
    CGImageDestinationAddImageFromSource(destination, source, 0, [kCGImagePropertyExifDictionary: exif] as CFDictionary)
    CGImageDestinationFinalize(destination)
    return data as Data
}
