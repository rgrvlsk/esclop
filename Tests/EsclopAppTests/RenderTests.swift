// SPDX-License-Identifier: GPL-3.0-or-later
//
// Renders the floating result's states and the drop zone, light and dark, with ImageRenderer. Set
// ESCLOP_RENDER_DIR to keep the PNGs (they go with UI pull requests); otherwise nothing is written
// and the test only checks that every state draws at the designed width (`keepRender`).

import AppKit
import EsclopCore
import EsclopIPC
@testable import EsclopAppKit
import SwiftUI
import Testing

@MainActor
@Suite struct RenderTests {
    /// A stand-in photo of a cove, drawn, not captured: full-bleed and saturated like the
    /// targets' pictures, so the card's inset, radii and glow read as they will on a real photo.
    static let cove: NSImage = NSImage(size: NSSize(width: 420, height: 280), flipped: false) { rect in
        func fill(_ points: [(CGFloat, CGFloat)], _ color: UInt32) {
            let path = NSBezierPath()
            path.move(to: NSPoint(x: points[0].0, y: points[0].1))
            for point in points.dropFirst() { path.line(to: NSPoint(x: point.0, y: point.1)) }
            path.close()
            Palette.color(color).setFill()
            path.fill()
        }
        let horizon: CGFloat = 170
        NSGradient(colors: [Palette.color(0x7CC4F6), Palette.color(0x1E9BEA)])?
            .draw(in: NSRect(x: 0, y: horizon, width: rect.width, height: rect.height - horizon), angle: 90)
        NSGradient(colors: [Palette.color(0x5ACBC3), Palette.color(0x0FB5C0), Palette.color(0x0A8FB0)])?
            .draw(in: NSRect(x: 0, y: 0, width: rect.width, height: horizon), angle: 90)
        fill([(0, horizon), (30, horizon + 9), (80, horizon + 12), (130, horizon)], 0x6F8FA0)
        fill([(210, horizon - 6), (250, horizon + 30), (300, horizon + 52), (360, horizon + 66), (420, horizon + 70), (420, 100), (330, 120), (260, 145)], 0x3F7A3A)
        fill([(230, horizon - 8), (270, horizon + 6), (330, horizon + 4), (420, horizon - 10), (420, 100), (330, 118), (262, 142)], 0xB98A55)
        fill([(140, 0), (420, 0), (420, 112), (340, 70), (250, 30)], 0xE0BA97)
        let foam = NSBezierPath()
        foam.move(to: NSPoint(x: 130, y: 2))
        foam.curve(to: NSPoint(x: 420, y: 118), controlPoint1: NSPoint(x: 250, y: 40), controlPoint2: NSPoint(x: 340, y: 80))
        foam.lineWidth = 6
        NSColor(white: 1, alpha: 0.85).setStroke()
        foam.stroke()
        return true
    }

    /// A picture of `size` with a light frame round its edge, so a crop shows.
    static func framed(_ size: NSSize) -> NSImage {
        NSImage(size: size, flipped: false) { rect in
            cove.draw(in: rect)
            NSColor.white.setStroke()
            let edge = NSBezierPath(rect: rect.insetBy(dx: 6, dy: 6))
            edge.lineWidth = 12
            edge.stroke()
            return true
        }
    }

    static let video = URL(fileURLWithPath: "/tmp/Screen Recording 2026-11-05 at 10.42.mov")
    static let shot = URL(fileURLWithPath: "/tmp/Screenshot 2026-11-05 at 10.42.png")

    func card(_ phase: ResultCard.Phase, source: URL = Self.shot, bytes: Int = 2_400_000, aggressive: Bool = false, origin: RequestOrigin = .clipboard) -> ResultCard {
        let card = ResultCard(jobID: UUID(), source: source, origin: origin, aggressive: aggressive, bytesBefore: bytes)
        card.thumbnail = Self.cove
        card.originalThumbnail = Self.cove
        set(card, phase)
        return card
    }

    func set(_ card: ResultCard, _ phase: ResultCard.Phase) {
        card.phase = phase
        switch phase {
        case .working: break
        case .failed: card.machine.failed(at: Date(), hideAfter: nil)
        case .notice: card.machine.notice(at: Date(), hideAfter: 3)
        default: card.machine.finished(at: Date(), hideAfter: nil)
        }
    }

    func saved(_ source: URL = Self.shot, before: Int = 2_400_000, after: Int = 612_000, kind: MediaKind = .image) -> OptimisationResult {
        var result = OptimisationResult(
            source: source, output: source, backup: URL(fileURLWithPath: "/tmp/backup"), kind: kind,
            bytesBefore: before, bytesAfter: after, startedAt: Date(), finishedAt: Date()
        )
        result.width = 2940
        result.height = 1912
        if kind == .video { result.duration = 37 }
        return result
    }

    @discardableResult
    func render(_ view: some View, name: String, scheme: ColorScheme) throws -> CGSize {
        // A pale neutral desktop like the targets', so the cream card and its shadow read true.
        let desktop = scheme == .dark
            ? [Palette.color(0x2E3034), Palette.color(0x1C1D20)]
            : [Palette.color(0xE6E1DD), Palette.color(0xD8D2CD)]
        let framed = view
            .padding(EdgeInsets(top: 52, leading: 24, bottom: 24, trailing: 24))
            .background(LinearGradient(colors: desktop.map { Color(nsColor: $0) }, startPoint: .topLeading, endPoint: .bottomTrailing))
            .environment(\.panelBackdrop, .flat)
            .environment(\.colorScheme, scheme)
        let renderer = ImageRenderer(content: framed)
        renderer.scale = 2
        let image = try #require(renderer.cgImage, "\(name) did not render")
        try keepRender(NSBitmapImageRep(cgImage: image), name: name, scheme: scheme)
        return CGSize(width: CGFloat(image.width) / 2 - 48, height: CGFloat(image.height) / 2 - 76)
    }

    func object(_ card: ResultCard) -> some View {
        FloatingResultView(card: card) { _ in }
    }

    /// A result's upload: going, done with the link copied, done with the link kept off the
    /// clipboard (something was copied meanwhile), and refused with the reason.
    @Test(arguments: [ColorScheme.light, .dark])
    func uploadStates(scheme: ColorScheme) throws {
        let uploading = card(.done(saved()))
        uploading.upload = .uploading(fraction: 0.4)
        let uploaded = card(.done(saved()))
        uploaded.upload = .uploaded(URL(string: "https://files.example.com/2026/11/photo.png")!)
        let ready = card(.done(saved()))
        ready.upload = .uploaded(URL(string: "https://files.example.com/2026/11/photo.png")!, copied: false)
        let failed = card(.done(saved()))
        failed.upload = .failed(Strings.format("The upload target refused the file (%d): %@.", 403, "AccessDenied, Access Denied"))
        for (name, card) in [("result-uploading", uploading), ("result-uploaded", uploaded), ("result-upload-ready", ready), ("result-upload-failed", failed)] {
            #expect(try render(object(card), name: name, scheme: scheme).width == Metrics.thumbnailWidth, "\(name) is a 208 pt card")
        }
    }

    /// "Differentiate without colour": work in progress carries a symbol beside its words, on the
    /// card, its detail and the menu's row, not only the aqua. The public key path is read-only
    /// on macOS 14; SwiftUI's underscored one sets the same value.
    @Test(arguments: [ColorScheme.light, .dark])
    func statesWithoutColour(scheme: ColorScheme) throws {
        let working = card(.working(fraction: 0.45))
        let detail = card(.working(fraction: 0.45))
        detail.machine.finished(at: Date(), hideAfter: nil)
        detail.machine.openDetail(at: Date())
        detail.machine.restarted()
        let views: [(String, AnyView)] = [
            ("differentiate-working", AnyView(object(working))),
            ("differentiate-working-detail", AnyView(object(detail))),
            ("differentiate-menu-row", AnyView(WorkingRow(file: AppModel.WorkingFile(id: UUID(), name: "Holiday.mov", fraction: 0.45) {}).frame(width: 320))),
            ("differentiate-failed", AnyView(object(card(.failed("The file is damaged."))))),
        ]
        for (name, view) in views {
            try render(view.environment(\._accessibilityDifferentiateWithoutColor, true), name: name, scheme: scheme)
        }
    }

    /// A file macOS keeps L'Esclop from reading: the card leads with Grant Access…, and the guide
    /// under System Settings names the row and the switch, for another app's data and a folder.
    @Test(arguments: [ColorScheme.light, .dark])
    func grantAccess(scheme: ColorScheme) throws {
        let source = FileManager.default.temporaryDirectory.appendingPathComponent("esclop-render-\(UUID().uuidString).jpg")
        try Data([1]).write(to: source)
        defer { try? FileManager.default.removeItem(at: source) }
        let refused = card(.failed(CardPresentation.message(for: EsclopError.notPermitted(EsclopError.noReadPermission))), source: source)
        refused.readAccess = .appData(appName: "Telegram", bundleID: "ru.keepcoder.Telegram")
        #expect(refused.presentation.actions.first == .grantAccess)
        #expect(try render(object(refused), name: "result-no-read-permission", scheme: scheme).width == Metrics.thumbnailWidth)
        for (name, access) in [("access-guide-app-data", ReadAccess.appData(appName: "Telegram", bundleID: "ru.keepcoder.Telegram")), ("access-guide-folder", .downloads)] {
            let size = try render(AccessGuideView(access: access, row: "L'Esclop.app") {}, name: name, scheme: scheme)
            #expect(size == CGSize(width: AccessGuidePanel.size.width, height: AccessGuidePanel.size.height), "\(name) is the panel's size")
        }
    }

    @Test(arguments: [ColorScheme.light, .dark])
    func ruleGlyphOnTheCapsule(scheme: ColorScheme) throws {
        let ruled = card(.done(saved(after: 410_000)))
        ruled.appliedRule = ClipboardRule(origin: .screenshot, inputType: "public.png", choice: OptimiseChoice(format: .webp))
        try render(object(ruled), name: "result-rule", scheme: scheme)
    }

    @Test(arguments: [ColorScheme.light, .dark])
    func floatingResultStates(scheme: ColorScheme) throws {
        // Hovered: a copied screenshot offers Copy, a dropped file Show in Finder.
        let hovered = card(.done(saved()))
        hovered.machine.pointerEntered(at: Date())
        let droppedHover = card(.done(saved()), origin: .dropZone)
        droppedHover.machine.pointerEntered(at: Date())
        // A photo with a tone: the hovered card glows in it.
        let toned = card(.done(saved()), origin: .dropZone)
        toned.thumbnail = Self.cove
        toned.machine.pointerEntered(at: Date())
        // A long video says the time left instead of the percentage.
        let long = card(.working(fraction: 0.3), source: Self.video, bytes: 148_000_000)
        long.startedAt = Date().addingTimeInterval(-5)
        long.expectedDuration = 80
        let thumbnails: [(String, ResultCard)] = [
            ("result-compressing", card(.working(fraction: 0.45))),
            ("result-compressing-long", long),
            ("result-saved", card(.done(saved()))),
            ("result-hover", hovered),
            ("result-hover-dropped", droppedHover),
            ("result-hover-tone", toned),
            ("result-grew", card(.done(saved(after: 2_470_000)))),
            ("result-harder", card(.done(saved(after: 360_000)), aggressive: true)),
            ("result-already-optimised", card(.unchanged(bytes: 41_200))),
            ("result-metadata-kept", card(.unchanged(bytes: 41_200, metadataKept: true))),
            ("result-metadata-removed", card(.done({ var result = saved(before: 41_200, after: 41_200); result.steps = ["Removed metadata"]; return result }()))),
            ("result-restored", card(.restored(saved()))),
            ("result-restored-trash", { let restored = card(.restored(saved())); restored.editInTrash = true; return restored }()),
            ("result-error", card(.failed(CardPresentation.message(for: EsclopError.unreadable(kind: .video))), source: Self.video)),
        ]
        for (name, card) in thumbnails {
            let size = try render(object(card), name: name, scheme: scheme)
            #expect(size.width == Metrics.thumbnailWidth, "\(name) is a 208 pt card")
        }
        // One the app shows: ⌃⇧C with nothing copied.
        try render(object(card(.notice(title: Strings.text("Nothing to optimise"), detail: Strings.text("Copy an image or a file first.")))), name: "result-notice", scheme: scheme)
        // A re-run that set an edited version aside says where it went.
        let trashed = card(.notice(title: Strings.text("Your edited version is in the Trash"), detail: Strings.text("It changed after optimising. The new result starts from the original.")))
        try render(object(trashed), name: "result-notice-trash", scheme: scheme)
        // A watched folder's burst, with its one action.
        let tooMany = card(.notice(
            title: WatchedFolders.tooManyTitle(.image, count: 4),
            detail: Strings.format("They appeared together in %@, so L’Esclop left them alone.", "~/Downloads")
        ))
        tooMany.noticeAction = (.optimiseAnyway, {})
        try render(object(tooMany), name: "result-notice-action", scheme: scheme)
        // "Show floating results" off: a drop that failed says so all the same.
        let failed = card(.notice(
            title: Strings.format("Could not optimise %@", "Holiday.mov"), detail: CardPresentation.message(for: EsclopError.toolMissing("ffmpeg"))
        ))
        try render(object(failed), name: "result-notice-failed", scheme: scheme)
    }

    /// A copied web address, downloaded and optimised: a copied file's card (Copy on hover;
    /// Save to Downloads and Save As in the detail), and the notice of a refused download.
    @Test(arguments: [ColorScheme.light, .dark])
    func downloadedAddress(scheme: ColorScheme) throws {
        let cove = WebDownload.folder.appendingPathComponent("3f9a1c2e/cove.jpg")
        let hovered = card(.done(saved(cove)), source: cove)
        hovered.machine.pointerEntered(at: Date())
        let detail = card(.done(saved(cove)), source: cove)
        detail.machine.openDetail(at: Date())
        try render(object(hovered), name: "result-address-hover", scheme: scheme)
        try render(object(detail), name: "result-address-detail", scheme: scheme)
        let refused = card(.notice(
            title: Strings.text("Could not download the copied address"),
            detail: CardPresentation.message(for: WebDownload.Refusal.notMedia(URL(string: "https://example.com/cove.jpg")!, type: "text/html"))
        ))
        try render(object(refused), name: "result-address-refused", scheme: scheme)
        // The offer of a copied address: its name, its host and the one action.
        let offer = card(.notice(title: "cove.jpg", detail: "images.example.com"))
        offer.noticeAction = (.download, {})
        try render(object(offer), name: "result-address-offer", scheme: scheme)
        // Under the pointer it looks the same and waits (`aNoticeWaitsUnderThePointer`).
        offer.machine.pointerEntered(at: Date())
        #expect(offer.machine.isDismissalPaused)
        try render(object(offer), name: "result-address-offer-hover", scheme: scheme)
        // The download itself, from its first byte: aqua, the name, the share received, Stop.
        let downloading = card(.working(fraction: 0.4), source: URL(fileURLWithPath: "/cove.jpg"), bytes: 0)
        downloading.downloading = true
        downloading.displayName = "cove.jpg"
        // Nothing has arrived yet to make a picture from.
        downloading.thumbnail = nil
        downloading.originalThumbnail = nil
        try render(object(downloading), name: "result-address-downloading", scheme: scheme)
    }

    /// The detail (pr2-detail-card): a dropped photo shows its folder, a copied screenshot goes back
    /// to the clipboard, and the states with no saving or an upload keep the same layout.
    @Test(arguments: [ColorScheme.light, .dark])
    func detailStates(scheme: ColorScheme) throws {
        let beach = URL(fileURLWithPath: "/tmp/Desktop/Beach.jpg")
        func open(_ card: ResultCard) -> ResultCard {
            card.machine.openDetail(at: Date())
            return card
        }
        let photo = open(card(.done(saved(beach)), source: beach, origin: .dropZone))
        photo.thumbnail = Self.cove
        let uploading = open(card(.done(saved())))
        uploading.upload = .uploading(fraction: 0.4)
        // Run again from the open detail: it stays open, aqua, with Stop as its charcoal button.
        let working = open(card(.done(saved(beach)), source: beach, origin: .dropZone))
        working.phase = .working(fraction: 0.45)
        working.machine.restarted()
        // A copied screenshot once saved: Show in Finder takes Save's place.
        let savedShot = open(card(.done(saved())))
        savedShot.savedCopy = URL(fileURLWithPath: "/tmp/Downloads/Copied image.png")
        // A photo that lost its location, camera and date shows the "Removed" strip.
        let stripped = open(card(.done(saved(beach)), source: beach, origin: .dropZone))
        stripped.thumbnail = Self.cove
        stripped.removedMetadata = [.location, .camera, .date]
        // A tall and a wide picture are fitted whole, not cropped.
        let tall = open(card(.done(saved(beach)), source: beach, origin: .dropZone))
        tall.thumbnail = Self.framed(NSSize(width: 300, height: 600))
        let wide = open(card(.done(saved(beach)), source: beach, origin: .dropZone))
        wide.thumbnail = Self.framed(NSSize(width: 900, height: 200))
        // Compare as a loupe: the hint, Done and the way to the Compare window; and the loupe
        // that could not read a file, which says so instead of showing one picture twice.
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("esclop-loupe-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let (before, after) = (folder.appendingPathComponent("Beach.jpg"), folder.appendingPathComponent("Beach.webp"))
        try Data([0]).write(to: before)
        try Data([0]).write(to: after)
        var compared = saved(before)
        compared.output = after
        func loupe(_ state: LoupeState) -> ResultCard {
            let card = open(card(.done(compared), source: before, origin: .dropZone))
            card.thumbnail = Self.cove
            card.loupe = state
            return card
        }
        var unreadable = LoupeState()
        unreadable.unreadable = true
        // A photo dropped from Safari lives in L'Esclop's temporary folder: a copied image's actions.
        let promised = Paths.temporary.appendingPathComponent("dropped/1a2b3c4d/Beach.jpg")
        let fromSafari = open(card(.done(saved(promised)), source: promised, origin: .dropZone))
        let details: [(String, ResultCard)] = [
            ("detail-dropped-temporary", fromSafari),
            ("detail-loupe", loupe(LoupeState())),
            ("detail-loupe-unreadable", loupe(unreadable)),
            ("detail-dropped", photo),
            ("detail-clipboard", open(card(.done(saved())))),
            ("detail-grew", open(card(.done(saved(after: 2_470_000)), origin: .dropZone))),
            ("detail-already-optimised", open(card(.unchanged(bytes: 41_200), origin: .dropZone))),
            ("detail-metadata-kept", open(card(.unchanged(bytes: 41_200, metadataKept: true), origin: .dropZone))),
            ("detail-uploading", uploading),
            ("detail-working", working),
            ("detail-metadata", stripped),
            ("detail-clipboard-saved", savedShot),
            ("detail-tall", tall),
            ("detail-wide", wide),
        ]
        for (name, card) in details {
            #expect(card.machine.level == .detail, "\(name) opened")
            #expect(try render(object(card), name: name, scheme: scheme).width == Metrics.detailWidth, "\(name) is 320 pt")
        }
    }

    /// The ring at a small, half, three-quarter and nearly whole saving: the dot never touches the
    /// figure.
    @Test(arguments: [ColorScheme.light, .dark])
    func savingRing(scheme: ColorScheme) throws {
        for percent in [5, 50, 75, 99] {
            let after = 2_400_000 * (100 - percent) / 100
            try render(object(card(.done(saved(after: after)))), name: "result-saved-\(percent)", scheme: scheme)
        }
    }

    /// The white dot clears the figure by 3 pt or more wherever the saving puts it, on the card
    /// and in the detail. Measured on the figure's rendered ink, at both ends of each percentage.
    @Test func theDotClearsTheFigure() throws {
        for ring in [CardFooter.ring, CardFooter.largeRing] {
            let radius = SavingGauge.radius(side: ring.side, lineWidth: ring.lineWidth)
            let dot = SavingGauge.dotRadius(lineWidth: ring.lineWidth)
            for percent in 1 ... 99 {
                let ink = try Self.ink(of: Figure(number: Figure.percentParts(percent).number, unit: "%", spoken: "", size: ring.figure))
                for saved in [Double(percent) - 0.5, Double(percent), Double(percent) + 0.49].map({ $0 / 100 }) {
                    let angle = CGFloat(SavingGauge.dotAngle(saved: saved, shape: .ring) * .pi / 180)
                    let centre = CGPoint(x: radius * cos(angle), y: radius * sin(angle))
                    let gap = ink.map { hypot($0.x - centre.x, $0.y - centre.y) }.min()! - dot
                    #expect(gap >= 3, "\(ring.side) pt ring at \(saved): the dot is \(gap) pt from the figure")
                }
            }
        }
    }

    /// The inked points of a view, in points from its centre, at 4x.
    static func ink(of view: some View) throws -> [CGPoint] {
        let renderer = ImageRenderer(content: view)
        renderer.scale = 4
        let rep = NSBitmapImageRep(cgImage: try #require(renderer.cgImage))
        let width = CGFloat(rep.pixelsWide) / 4, height = CGFloat(rep.pixelsHigh) / 4
        var points: [CGPoint] = []
        for y in 0 ..< rep.pixelsHigh {
            for x in 0 ..< rep.pixelsWide where (rep.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.1 {
                points.append(CGPoint(x: (CGFloat(x) + 0.5) / 4 - width / 2, y: (CGFloat(y) + 0.5) / 4 - height / 2))
            }
        }
        return points
    }

    /// A round button drawn smaller than the pointer minimum still takes the whole target.
    @Test func smallRoundButtonsTakeAWholePointerTarget() throws {
        #expect(Spacing.hit >= 28)
        for size in [CardFace.closeSize, DetailCard.closeSize, Metrics.toolSize] {
            let image = try #require(ImageRenderer(content: PillButton(action: .dismiss, size: size) { _ in }).cgImage)
            #expect(CGFloat(image.width) >= Spacing.hit && CGFloat(image.height) >= Spacing.hit, "\(size) pt button")
        }
    }

    @Test(arguments: [ColorScheme.light, .dark])
    func dropZone(scheme: ColorScheme) throws {
        try render(DropZoneView(state: DropZoneState(fileCount: 3)), name: "drop-zone", scheme: scheme)
        try render(DropZoneView(state: DropZoneState(fileCount: 3, hovering: true)), name: "drop-zone-hover", scheme: scheme)
        try render(DropZoneView(state: DropZoneState(fileCount: 1, hovering: true, harder: true)), name: "drop-zone-harder", scheme: scheme)
        // Preset zones: four in the grid with one under the drag, and three on the other side. A
        // long name is cut in its middle.
        let zones = [
            PresetZone(name: "to WebP", icon: "photo", builtIn: true), PresetZone(name: "fit under 1 MB", icon: "arrow.down.circle", builtIn: true),
            PresetZone(name: "Screenshots for the blog post header images", icon: "camera.viewfinder"), PresetZone(name: "Share", icon: "square.and.arrow.up"),
        ]
        let four = try render(DropZoneView(state: DropZoneState(fileCount: 2, zones: zones, hoveredZone: "fit under 1 MB")), name: "drop-zone-presets", scheme: scheme)
        #expect(four.width > DropTiles.plainWidth * 4, "the zones sit beside the plain target")
        try render(DropZoneView(state: DropZoneState(fileCount: 0, zones: Array(zones.prefix(3)), zonesLeading: false)), name: "drop-zone-presets-left", scheme: scheme)
        // ⌥ held: the line says the originals stay; under the pointer after an ⌥ tap: how to hide it.
        try render(DropZoneView(state: DropZoneState(fileCount: 3, hovering: true, keepOriginals: true, zones: Array(zones.prefix(2)))), name: "drop-zone-keep", scheme: scheme)
        try render(DropZoneView(state: DropZoneState(fileCount: 3, atPointer: true, zones: Array(zones.prefix(2)))), name: "drop-zone-pointer", scheme: scheme)
        // One zone with a long name: over it the line names the whole pipeline in two lines, in
        // room kept from the start, so nothing moves under the drag (with ⌥ too).
        let long = [zones[2]]
        let rest = try render(DropZoneView(state: DropZoneState(fileCount: 2, zones: long)), name: "drop-zone-preset-long", scheme: scheme)
        let over = try render(DropZoneView(state: DropZoneState(fileCount: 2, zones: long, hoveredZone: zones[2].name)), name: "drop-zone-preset-long-hover", scheme: scheme)
        let keep = try render(DropZoneView(state: DropZoneState(fileCount: 2, keepOriginals: true, zones: long, hoveredZone: zones[2].name)), name: "drop-zone-preset-long-keep", scheme: scheme)
        #expect(over == rest && keep == rest, "\(rest) → \(over), \(keep)")
    }

    @Test(arguments: [ColorScheme.light, .dark])
    func menuBarGlyph(scheme: ColorScheme) throws {
        let glyph = try #require(MenuBarLabel.customGlyph, "MenuBarIcon.pdf ships in the module's resources")
        #expect(glyph.isTemplate, "macOS tints it for the menu bar")
        #expect(glyph.size.height == 18)
        let bar = scheme == .dark ? Color(white: 0.17) : Color(white: 0.93)
        try renderBar(MenuBarLabel(model: Harness().model), background: bar, name: "menu-bar-glyph", scheme: scheme)
    }

    /// A strip like the menu bar: 24 pt high, the glyph at its real size, rendered at 2x.
    func renderBar(_ view: some View, background: Color, name: String, scheme: ColorScheme) throws {
        let renderer = ImageRenderer(content: view.padding(.horizontal, 12).frame(height: 24).background(background).environment(\.colorScheme, scheme))
        renderer.scale = 2
        let image = try #require(renderer.cgImage)
        try keepRender(NSBitmapImageRep(cgImage: image), name: name, scheme: scheme)
    }

    /// The detail's "…" menu rows, in the card's fill: a row with a card key shows it at its end.
    @Test(arguments: [ColorScheme.light, .dark])
    func detailMenuRows(scheme: ColorScheme) throws {
        let photo = card(.done(saved(URL(fileURLWithPath: "/tmp/Desktop/Beach.jpg"))), source: URL(fileURLWithPath: "/tmp/Desktop/Beach.jpg"), origin: .dropZone)
        let info = photo.presentation
        #expect(info.menu.contains(.compare))
        let rows = VStack(spacing: 0) {
            ForEach(Array(info.menu.enumerated()), id: \.element) { index, action in
                LiquidMenuRow(separated: index > 0, action: action, highlighted: index == 1, hover: { _ in }, choose: {})
            }
        }
        .padding(.vertical, LiquidMenu.inset)
        .frame(width: LiquidMenu.width)
        .background(RoundedRectangle(cornerRadius: LiquidMenu.radius, style: .continuous).fill(info.surface))
        try render(rows, name: "result-detail-menu", scheme: scheme)
    }

    /// What a PDF's and a song's "…" add (HC-37): Pages as Images, Extract Cover; and the card
    /// that stands for the pages' folder, closed and open.
    @Test(arguments: [ColorScheme.light, .dark])
    func besideTheFileActions(scheme: ColorScheme) throws {
        let pdf = URL(fileURLWithPath: "/tmp/Desktop/Dossier.pdf")
        let song = URL(fileURLWithPath: "/tmp/Music/Song.mp3")
        let document = card(.done(saved(pdf, before: 12_800_000, after: 3_100_000, kind: .pdf)), source: pdf, origin: .dropZone)
        let music = card(.done(saved(song, before: 9_000_000, after: 6_200_000, kind: .audio)), source: song, origin: .dropZone)
        music.hasCoverArt = true
        for (name, card, action) in [("result-detail-menu-pdf", document, CardPresentation.Action.pagesAsImages), ("result-detail-menu-audio", music, .extractCover)] {
            let info = card.presentation
            #expect(info.menu.contains(action))
            let rows = VStack(spacing: 0) {
                ForEach(Array(info.menu.enumerated()), id: \.element) { index, row in
                    LiquidMenuRow(separated: index > 0, action: row, highlighted: row == action, hover: { _ in }, choose: {})
                }
            }
            .padding(.vertical, LiquidMenu.inset)
            .frame(width: LiquidMenu.width)
            .background(RoundedRectangle(cornerRadius: LiquidMenu.radius, style: .continuous).fill(info.surface))
            try render(rows, name: name, scheme: scheme)
        }
        let folder = URL(fileURLWithPath: "/tmp/Desktop/Dossier pages", isDirectory: true)
        var result = saved(pdf, before: 12_800_000, after: 4_600_000)
        result.output = folder
        result.backup = nil
        result.width = nil
        result.height = nil
        let pages = card(.done(result), source: pdf, origin: .app)
        pages.pages = 28
        try render(object(pages), name: "result-pages", scheme: scheme)
        pages.machine.openDetail(at: Date())
        try render(object(pages), name: "result-pages-detail", scheme: scheme)
    }

    @Test(arguments: [ColorScheme.light, .dark])
    func stackOfThree(scheme: ColorScheme) throws {
        let harness = Harness()
        harness.model.add(card(.done(saved())))
        harness.model.add(card(.done(saved(after: 1_100_000))))
        harness.model.add(card(.working(fraction: 0.7)))
        harness.model.add(card(.done(saved(after: 300_000))))
        #expect(harness.model.visibleCards.count == 3)
        try render(FloatingStackView(model: harness.model), name: "stack", scheme: scheme)
    }

    /// The newest result is hovered: its buttons lie over its own picture and its glow does not
    /// move its neighbours.
    @Test(arguments: [ColorScheme.light, .dark])
    func stackWithHoverButtons(scheme: ColorScheme) throws {
        let harness = Harness()
        harness.model.add(card(.done(saved(after: 1_100_000))))
        harness.model.add(card(.done(saved(after: 257_000))))
        let hovered = card(.done(saved()))
        harness.model.add(hovered)
        hovered.machine.pointerEntered(at: Date())
        #expect(hovered.machine.showsHoverButtons)
        try render(FloatingStackView(model: harness.model), name: "stack-hover", scheme: scheme)
    }
}
