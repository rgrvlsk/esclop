// SPDX-License-Identifier: GPL-3.0-or-later
import EsclopCore
@testable import EsclopOptimisers
import Foundation
import CoreImage
import ImageIO
import Testing
import UniformTypeIdentifiers

@Suite struct ImageEngineTests {
    /// A file L'Esclop may not read says so, not "damaged" or "cannot optimise this kind":
    /// named as an image, and without an extension.
    @Test func aFileItMayNotReadSaysSo() async throws {
        let world = try await TestWorld()
        defer { Task { await world.finish() } }
        for name in ["private.png", "private"] {
            let file = world.file(name)
            try Fixture.png(file)
            try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path) }
            await #expect(throws: EsclopError.notPermitted(EsclopError.noReadPermission)) {
                try await world.engine.optimise(file, request: world.request(file), progress: { _ in })
            }
        }
    }

    @Test func optimisePNGInPlaceKeepsABackupAndMarksTheFile() async throws {
        let world = try await TestWorld()
        defer { Task { await world.finish() } }
        let png = world.file("shot.png")
        try Fixture.png(png)
        let before = Inspect.bytes(png)

        let result = try await world.engine.optimise(png, request: world.request(png), progress: { _ in })
        #expect(result.output == png)
        #expect(result.bytesBefore == before)
        #expect(result.bytesAfter < before)
        #expect(Inspect.bytes(png) == result.bytesAfter)
        #expect(Inspect.type(png) == .png)
        #expect(OptimisedMark.isMarked(png))
        let backup = try #require(result.backup)
        #expect(Inspect.bytes(backup) == before)
        #expect(world.backups.entries().first?.output?.path == png.standardizedFileURL.path)
        #expect(result.kind == .image)
        #expect(result.width == 320 && result.height == 240)

        // Undo.
        try world.backups.restore(result)
        #expect(Inspect.bytes(png) == before)
    }

    /// Each file of a job is a result of its own; the request id is kept beside it.
    @Test func theFilesOfOneRequestGetResultsOfTheirOwn() async throws {
        let world = try await TestWorld()
        defer { Task { await world.finish() } }
        let first = world.file("a.png"), second = world.file("b.png")
        try Fixture.png(first)
        try Fixture.png(second)
        let request = world.request(first, second)
        let results = [
            try await world.engine.optimise(first, request: request, progress: { _ in }),
            try await world.engine.optimise(second, request: request, progress: { _ in }),
        ]
        #expect(results[0].id != results[1].id)
        #expect(results.map(\.requestID) == [request.id, request.id])
    }

    @Test func alreadyOptimisedFilesAreLeftAlone() async throws {
        let world = try await TestWorld()
        defer { Task { await world.finish() } }
        let png = world.file("twice.png")
        try Fixture.png(png)
        _ = try await world.engine.optimise(png, request: world.request(png), progress: { _ in })
        let once = try Data(contentsOf: png)
        await #expect(throws: EsclopError.alreadySmaller) {
            try await world.engine.optimise(png, request: world.request(png), progress: { _ in })
        }
        #expect(try Data(contentsOf: png) == once)
        #expect(world.backups.entries().count == 1)
    }

    @Test func optimiseJPEGStripsLocationButKeepsOrientation() async throws {
        let world = try await TestWorld()
        defer { Task { await world.finish() } }
        let jpeg = world.file("photo.jpg")
        try Fixture.jpeg(jpeg, orientation: 6)
        #expect(Inspect.properties(jpeg)[kCGImagePropertyGPSDictionary] != nil)

        let result = try await world.engine.optimise(jpeg, request: world.request(jpeg, location: .sameFolder), progress: { _ in })
        #expect(result.output.lastPathComponent == "photo-optimised.jpg")
        #expect(result.bytesAfter < result.bytesBefore)
        #expect(result.backup == nil)
        let properties = Inspect.properties(result.output)
        #expect(properties[kCGImagePropertyGPSDictionary] == nil)
        #expect(properties[kCGImagePropertyOrientation] as? Int == 6)
        // The original is untouched outside in-place mode.
        #expect(Inspect.properties(jpeg)[kCGImagePropertyGPSDictionary] != nil)
    }

    @Test func metadataSurvivesWhenStrippingIsOff() async throws {
        let world = try await TestWorld()
        defer { Task { await world.finish() } }
        try EsclopSettings.stripMetadata.set(false, in: world.settings)
        let jpeg = world.file("keep.jpg")
        try Fixture.jpeg(jpeg)
        let result = try await world.engine.optimise(jpeg, request: world.request(jpeg), progress: { _ in })
        #expect(Inspect.properties(result.output)[kCGImagePropertyGPSDictionary] != nil)
    }

    @Test func convertProducesTheRightType() async throws {
        let world = try await TestWorld()
        defer { Task { await world.finish() } }
        let png = world.file("logo.png")
        try Fixture.png(png)

        let jpeg = try await world.engine.convert(png, to: .jpeg, request: world.request(png, location: .sameFolder), progress: { _ in })
        #expect(jpeg.output.pathExtension == "jpg")
        #expect(Inspect.type(jpeg.output) == .jpeg)
        #expect(FileManager.default.fileExists(atPath: png.path))

        let heic = try await world.engine.convert(png, to: .heic, request: world.request(png, location: .sameFolder), progress: { _ in })
        #expect(Inspect.type(heic.output) == .heic)

        let tiff = try await world.engine.convert(png, to: .tiff, request: world.request(png, location: .temporary), progress: { _ in })
        #expect(Inspect.type(tiff.output) == .tiff)

        let pdf = try await world.engine.convert(png, to: .pdf, request: world.request(png, location: .sameFolder), progress: { _ in })
        #expect(MediaKind.of(pdf.output) == .pdf)
    }

    @Test func convertInPlaceReplacesTheOriginal() async throws {
        let world = try await TestWorld()
        defer { Task { await world.finish() } }
        let heic = world.file("phone.heic")
        try Fixture.heic(heic)
        let result = try await world.engine.convert(heic, to: .jpeg, request: world.request(heic), progress: { _ in })
        #expect(result.output.lastPathComponent == "phone.jpg")
        #expect(Inspect.type(result.output) == .jpeg)
        #expect(!FileManager.default.fileExists(atPath: heic.path))
        let backup = try #require(result.backup)
        #expect(Inspect.type(backup) == .heic)
    }

    @Test func formatsTheEngineCannotWriteFailClearly() async throws {
        let world = try await TestWorld()
        defer { Task { await world.finish() } }
        let png = world.file("a.png")
        try Fixture.png(png)
        do {
            _ = try await world.engine.convert(png, to: .webp, request: world.request(png, location: .sameFolder), progress: { _ in })
            Issue.record("the fake engine does not write WebP")
        } catch let EsclopError.unsupportedFile(message) {
            #expect(message.contains("WEBP"))
        }
        #expect(FileManager.default.fileExists(atPath: png.path))
    }

    @Test func automaticOriginsConvertByTheSettingsLists() async throws {
        let world = try await TestWorld()
        defer { Task { await world.finish() } }
        try EsclopSettings.formatsToConvertToJPEG.set(["heic"], in: world.settings)
        let heic = world.file("auto.heic")
        try Fixture.heic(heic)
        let cli = try await world.engine.optimise(heic, request: world.request(heic, location: .sameFolder), progress: { _ in })
        #expect(Inspect.type(cli.output) == .heic)
        let clipboard = try await world.engine.optimise(heic, request: world.request(heic, origin: .clipboard, location: .sameFolder), progress: { _ in })
        #expect(Inspect.type(clipboard.output) == .jpeg)
    }

    @Test func downscaleHalvesTheSize() async throws {
        let world = try await TestWorld()
        defer { Task { await world.finish() } }
        let png = world.file("big.png")
        try Fixture.png(png, width: 400, height: 300)
        let result = try await world.engine.downscale(png, factor: 0.5, request: world.request(png, location: .sameFolder), progress: { _ in })
        #expect(Inspect.size(result.output)! == (200, 150))
        #expect(result.steps.contains("Resized to 200x150"))
    }

    @Test func cropToAspectRatioAndLongEdge() async throws {
        let world = try await TestWorld()
        defer { Task { await world.finish() } }
        let jpeg = world.file("wide.jpg")
        try Fixture.jpeg(jpeg, width: 400, height: 300)

        let square = try await world.engine.crop(jpeg, to: CropSize(aspectRatio: "1:1"), request: world.request(jpeg, location: .sameFolder), progress: { _ in })
        #expect(Inspect.size(square.output)! == (300, 300))

        let small = try await world.engine.crop(jpeg, to: CropSize(longEdge: 160, aspectRatio: "16:9"), request: world.request(jpeg, location: .sameFolder), progress: { _ in })
        #expect(Inspect.size(small.output)! == (160, 90))

        let smart = try await world.engine.crop(jpeg, to: CropSize(width: 100, height: 100, smart: true), request: world.request(jpeg, location: .sameFolder), progress: { _ in })
        #expect(Inspect.size(smart.output)! == (100, 100))

        let long = try await world.engine.crop(jpeg, to: CropSize(longEdge: 200), request: world.request(jpeg, location: .sameFolder), progress: { _ in })
        #expect(Inspect.size(long.output)! == (200, 150))
    }

    /// Vision waits for Swift's own threads: asked from all of them at once, it never ended.
    @Test func manySmartCropsAtOnceEnd() async throws {
        let world = try await TestWorld()
        defer { Task { await world.finish() } }
        let jpeg = world.file("wide.jpg")
        try Fixture.jpeg(jpeg, width: 400, height: 300)
        try await withThrowingTaskGroup(of: (Int, Int)?.self) { group in
            for _ in 0 ..< ProcessInfo.processInfo.activeProcessorCount * 3 {
                group.addTask {
                    let request = world.request(jpeg, location: .temporary)
                    let result = try await world.engine.crop(jpeg, to: CropSize(width: 100, height: 100, smart: true), request: request, progress: { _ in })
                    return Inspect.size(result.output)
                }
            }
            for try await size in group { #expect(size! == (100, 100)) }
        }
    }

    /// A damaged image says so plainly, and a file of another kind is still unsupported.
    @Test func aDamagedImageIsUnreadable() async throws {
        let world = try await TestWorld()
        defer { Task { await world.finish() } }
        let broken = world.file("broken.png")
        try Data("not a picture".utf8).write(to: broken)
        await #expect(throws: EsclopError.unreadable(kind: .image)) {
            _ = try await world.engine.optimise(broken, request: world.request(broken), progress: { _ in })
        }
    }

    @Test func freeCropKeepsTheRegionAndScalesIt() async throws {
        let world = try await TestWorld()
        defer { Task { await world.finish() } }
        let jpeg = world.file("free.jpg")
        try Fixture.jpeg(jpeg, width: 400, height: 300)
        let region = CropRect(x: 50, y: 40, width: 200, height: 100)

        let kept = try await world.engine.crop(jpeg, to: CropSize(rect: region), request: world.request(jpeg, location: .sameFolder), progress: { _ in })
        #expect(Inspect.size(kept.output)! == (200, 100))

        // A size in pixels scales the region, keeping its shape when only one side is given.
        let scaled = try await world.engine.crop(jpeg, to: CropSize(width: 100, rect: region), request: world.request(jpeg, location: .sameFolder), progress: { _ in })
        #expect(Inspect.size(scaled.output)! == (100, 50))

        // A region running off the picture keeps only what is inside.
        let edge = CropSize(rect: CropRect(x: 300, y: 200, width: 400, height: 400))
        #expect(edge.targetSize(fromWidth: 400, height: 300) == (100, 100))
        #expect(edge.cropsAspect(fromWidth: 400, height: 300))
        #expect(!CropSize(rect: CropRect(x: 0, y: 0, width: 400, height: 300)).cropsAspect(fromWidth: 400, height: 300))
    }

    @Test func orientedPhotosCropInDisplaySpace() async throws {
        let world = try await TestWorld()
        defer { Task { await world.finish() } }
        let jpeg = world.file("rotated.jpg")
        try Fixture.jpeg(jpeg, width: 400, height: 300, orientation: 6) // shows as 300x400
        let result = try await world.engine.crop(jpeg, to: CropSize(aspectRatio: "1:2"), request: world.request(jpeg, location: .sameFolder), progress: { _ in })
        #expect(Inspect.size(result.output)! == (200, 400))
    }

    @Test func fitUnderSizeLandsUnderTheTarget() async throws {
        let world = try await TestWorld()
        defer { Task { await world.finish() } }
        let jpeg = world.file("fit.jpg")
        try Fixture.jpeg(jpeg, width: 800, height: 600)
        let target = Inspect.bytes(jpeg) / 6
        let result = try await world.engine.fit(jpeg, underBytes: target, request: world.request(jpeg, location: .sameFolder), progress: { _ in })
        #expect(result.bytesAfter <= target)
        #expect(Inspect.bytes(result.output) <= target)
        #expect(result.steps.last?.hasPrefix("Fit under") == true)

        // Already under: nothing to do, the file stays as it is.
        var keep = world.request(jpeg)
        keep.stripMetadata = false
        let roomy = try await world.engine.fit(jpeg, underBytes: Inspect.bytes(jpeg) * 2, request: keep, progress: { _ in })
        #expect(roomy.output == jpeg)
        #expect(roomy.bytesAfter == roomy.bytesBefore)

        // Elsewhere, a copy lands where asked, also over a file that is there.
        let content = try Data(contentsOf: jpeg)
        for name in ["new.jpg", "taken.jpg"] {
            let named = world.file(name)
            if name == "taken.jpg" { try Data("older".utf8).write(to: named) }
            var request = world.request(jpeg, location: .path(named.path))
            request.stripMetadata = false
            let copied = try await world.engine.fit(jpeg, underBytes: content.count * 2, request: request, progress: { _ in })
            #expect(copied.output.lastPathComponent == name)
            #expect(try Data(contentsOf: named) == content, "\(name)")
        }
        #expect(try world.backups.entries().contains { try Data(contentsOf: $0.backup) == Data("older".utf8) })

        // Not under the name of another format.
        var misnamed = world.request(jpeg, location: .path(world.file("wrong.png").path))
        misnamed.stripMetadata = false
        await #expect(throws: EsclopError.self) {
            try await world.engine.fit(jpeg, underBytes: content.count * 2, request: misnamed, progress: { _ in })
        }
        #expect(!FileManager.default.fileExists(atPath: world.file("wrong.png").path))

        // Impossible targets fail without touching the file.
        let before = Inspect.bytes(jpeg)
        await #expect(throws: EsclopError.self) {
            try await world.engine.fit(jpeg, underBytes: 200, request: world.request(jpeg), progress: { _ in })
        }
        #expect(Inspect.bytes(jpeg) == before)
    }

    /// The engine answers with its smallest try when nothing fits: that was reported as a success,
    /// and took the file's place.
    @Test(.enabled(if: Harness.hasRealEngine)) func aFitThatCannotBeMadeFails() async throws {
        let world = try await TestWorld(realEngine: true)
        defer { Task { await world.finish() } }
        let photo = world.file("photo.jpg")
        try Fixture.jpeg(photo, width: 800, height: 600)
        let before = try Data(contentsOf: photo)
        for format in [nil, .png, .webp, .avif] as [OutputFormat?] {
            var request = world.request(photo)
            request.format = format
            let error = await #expect(throws: EsclopError.self, "\(String(describing: format))") {
                try await world.engine.fit(photo, underBytes: 99, request: request, progress: { _ in })
            }
            guard case let .cannotFit(limit, smallest?) = error else { Issue.record("\(String(describing: error))"); continue }
            #expect(limit == 99 && smallest > 99)
            #expect(try Data(contentsOf: photo) == before)
            #expect(try FileManager.default.contentsOfDirectory(atPath: world.folder.path).filter { $0.hasPrefix("photo") } == ["photo.jpg"])
        }
    }

    @Test func stripMetadataRemovesGPS() async throws {
        let world = try await TestWorld()
        defer { Task { await world.finish() } }
        let jpeg = world.file("gps.jpg")
        try Fixture.jpeg(jpeg)
        let result = try await world.engine.stripMetadata(jpeg, request: world.request(jpeg))
        #expect(Inspect.properties(result.output)[kCGImagePropertyGPSDictionary] == nil)
        #expect(Inspect.type(result.output) == .jpeg)
    }

    /// The request's choice wins over the stripMetadata setting either way: Restore in the detail
    /// and the options' switch keep a file's metadata with the setting on.
    @Test func theRequestDecidesWhetherMetadataStays() async throws {
        let world = try await TestWorld()
        defer { Task { await world.finish() } }
        #expect(EsclopSettings.stripMetadata.value(in: world.settings), "the setting is on by default")
        for (keep, name) in [(true, "kept.jpg"), (false, "followed.jpg")] {
            let jpeg = world.file(name)
            try Fixture.jpeg(jpeg)
            var request = world.request(jpeg)
            request.stripMetadata = keep ? false : nil
            let result = try await world.engine.optimise(jpeg, request: request, progress: { _ in })
            let gps = Inspect.properties(result.output)[kCGImagePropertyGPSDictionary]
            #expect((gps != nil) == keep, "\(name)")
        }
    }

    /// An agent may only add stripping: false from MCP never keeps what the setting strips.
    @Test func anAgentCannotKeepMetadataTheSettingStrips() async throws {
        let world = try await TestWorld()
        defer { Task { await world.finish() } }
        let jpeg = world.file("agent.jpg")
        try Fixture.jpeg(jpeg)
        var request = world.request(jpeg, origin: .mcp, location: .sameFolder)
        request.stripMetadata = false
        let result = try await world.engine.optimise(jpeg, request: request, progress: { _ in })
        #expect(Inspect.properties(result.output)[kCGImagePropertyGPSDictionary] == nil, "the setting strips, so it is stripped")

        try EsclopSettings.stripMetadata.set(false, in: world.settings)
        let kept = world.file("agent-kept.jpg")
        try Fixture.jpeg(kept)
        var adding = world.request(kept, origin: .mcp, location: .sameFolder)
        adding.stripMetadata = true
        let stripped = try await world.engine.optimise(kept, request: adding, progress: { _ in })
        #expect(Inspect.properties(stripped.output)[kCGImagePropertyGPSDictionary] == nil, "an agent can still ask for more")
    }

    @Test func watermarkLandsOnThePicture() async throws {
        let world = try await TestWorld()
        defer { Task { await world.finish() } }
        let jpeg = world.file("base.jpg")
        let mark = world.file("mark.png")
        try Fixture.jpeg(jpeg)
        try Fixture.png(mark, width: 64, height: 32, alpha: true)
        let result = try await world.engine.watermark(jpeg, image: mark, position: WatermarkCorner.topLeft, opacity: 0.5, scale: 0.25, request: world.request(jpeg, location: .sameFolder), progress: { _ in })
        #expect(Inspect.type(result.output) == .jpeg)
        #expect(Inspect.size(result.output)! == (320, 240))
        #expect(result.steps.first == "Added a watermark (topLeft)")
        // The watermarked picture keeps the source's density, also when stripping.
        let print = world.file("print.jpg")
        try Fixture.write(try Fixture.gradient(width: 320, height: 240, deep: false, alpha: false), to: print, type: .jpeg,
                          properties: [kCGImageDestinationLossyCompressionQuality: 1.0, kCGImagePropertyDPIWidth: 300, kCGImagePropertyDPIHeight: 300])
        var stripping = world.request(print, location: .temporary)
        stripping.stripMetadata = true
        let marked = try await world.engine.watermark(print, image: mark, request: stripping, progress: { _ in })
        #expect(ImageInfo.probe(marked.output)?.dpi == 300)
    }

    @Test(.enabled(if: Harness.hasGifsicle)) func animatedGIFsStayAnimated() async throws {
        let world = try await TestWorld()
        defer { Task { await world.finish() } }
        let gif = world.file("anim.gif")
        try Fixture.gif(gif, frames: 5, size: 120)
        let result = try await world.engine.optimise(gif, request: world.request(gif, location: .sameFolder), progress: { _ in })
        #expect(ImageInfo.probe(result.output)?.frameCount == 5)
        let half = try await world.engine.downscale(gif, factor: 0.5, request: world.request(gif, location: .sameFolder), progress: { _ in })
        #expect(Inspect.size(half.output)! == (60, 60))
        #expect(ImageInfo.probe(half.output)?.frameCount == 5)
    }

    @Test func agentsMayNotOverwriteOriginalsByDefault() async throws {
        let world = try await TestWorld()
        defer { Task { await world.finish() } }
        let png = world.file("agent.png")
        try Fixture.png(png)
        await #expect(throws: EsclopError.self) {
            try await world.engine.optimise(png, request: world.request(png, origin: .mcp), progress: { _ in })
        }
        let elsewhere = try await world.engine.optimise(png, request: world.request(png, origin: .mcp, location: .temporary), progress: { _ in })
        #expect(elsewhere.output != png)
        try EsclopSettings.allowOverwriteOriginals.set(true, in: world.settings)
        let inPlace = try await world.engine.optimise(png, request: world.request(png, origin: .mcp), progress: { _ in })
        #expect(inPlace.output == png)
    }

    @Test func progressGoesFromZeroToOne() async throws {
        let world = try await TestWorld()
        defer { Task { await world.finish() } }
        let png = world.file("progress.png")
        try Fixture.png(png)
        let fractions = Fractions()
        _ = try await world.engine.optimise(png, request: world.request(png, location: .temporary), progress: { fractions.add($0.fraction) })
        #expect(fractions.values.first == 0)
        #expect(fractions.values.last == 1)
        #expect(fractions.values.contains(0.5))
    }

    @Test func missingFilesAndUnknownTypes() async throws {
        let world = try await TestWorld()
        defer { Task { await world.finish() } }
        let missing = world.file("nope.png")
        await #expect(throws: EsclopError.fileNotFound(missing.path)) {
            try await world.engine.optimise(missing, request: world.request(missing), progress: { _ in })
        }
        let text = world.file("notes.txt")
        try Data("hello".utf8).write(to: text)
        await #expect(throws: EsclopError.unsupportedFile("notes.txt")) {
            try await world.engine.optimise(text, request: world.request(text), progress: { _ in })
        }
        #expect(!world.engine.supports(text))
        #expect(world.engine.supports(world.file("a.heic")))
    }
}

@Suite(.enabled(if: Harness.hasRealEngine)) struct RealEngineTests {
    @Test func everyImageFormatThroughTheRustEngine() async throws {
        let world = try await TestWorld(realEngine: true)
        defer { Task { await world.finish() } }
        let png = world.file("real.png")
        try Fixture.png(png)
        for format in [OutputFormat.png, .jpeg, .webp, .avif] {
            let result = try await world.engine.convert(png, to: format, request: world.request(png, location: .temporary), progress: { _ in })
            #expect(Inspect.type(result.output) == format.utType, "\(format)")
        }
        let fit = try await world.engine.fit(png, underBytes: Inspect.bytes(png) / 4, request: world.request(png, location: .temporary), progress: { _ in })
        #expect(fit.bytesAfter <= Inspect.bytes(png) / 4)
    }
}

@Suite struct HDRTests {
    /// An HDR HEIC with a gain map, made with Core Image (macOS 15+), with `properties` (EXIF,
    /// GPS, orientation) as an iPhone writes them.
    @available(macOS 15, *)
    static func hdrHEIC(_ url: URL, properties: [String: Any] = [:]) throws {
        let space = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!
        let bright = CIImage(color: CIColor(red: 3, green: 2.5, blue: 2, colorSpace: space)!).cropped(to: CGRect(x: 0, y: 0, width: 160, height: 120))
        let dark = CIImage(color: CIColor(red: 0.2, green: 0.3, blue: 0.4, colorSpace: space)!).cropped(to: CGRect(x: 160, y: 0, width: 160, height: 120))
        let hdr = bright.composited(over: dark).cropped(to: CGRect(x: 0, y: 0, width: 320, height: 120))
        let sdr = hdr.applyingFilter("CIToneMapHeadroom", parameters: ["inputTargetHeadroom": 1.0])
        try CIContext().writeHEIFRepresentation(
            of: sdr.settingProperties(properties), to: url, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.displayP3)!,
            options: [.hdrImage: hdr]
        )
    }

    @Test func gainMapsSurviveOptimiseAndResize() async throws {
        guard #available(macOS 15, *) else { return }
        let world = try await TestWorld()
        defer { Task { await world.finish() } }
        let heic = world.file("hdr.heic")
        try Self.hdrHEIC(heic)
        try #require(ImageInfo.probe(heic)?.hasGainMap == true)

        let same = try await world.engine.convert(heic, to: .jpeg, request: world.request(heic, location: .temporary), progress: { _ in })
        #expect(ImageInfo.probe(same.output)?.hasGainMap == true)
        #expect(same.steps.contains("Kept the HDR gain map"))

        // A flat test image is tiny, so a pure downscale may not shrink it; resizing via crop may grow.
        let half = try await world.engine.crop(heic, to: CropSize(width: 160), request: world.request(heic, location: .temporary), progress: { _ in })
        #expect(ImageInfo.probe(half.output)?.hasGainMap == true)
        #expect(Inspect.size(half.output)! == (160, 60))

        try EsclopSettings.keepHDR.set(false, in: world.settings)
        let sdr = try await world.engine.convert(heic, to: .jpeg, request: world.request(heic, location: .temporary), progress: { _ in })
        #expect(ImageInfo.probe(sdr.output)?.hasGainMap == false)
    }

    /// A resized iPhone HDR photo loses its location, camera and EXIF with strip on and keeps
    /// them with it off; either way the gain map stays and the picture stands upright (it was
    /// rebuilt by Core Image, which kept the GPS whatever strip said).
    @Test func aResizedHDRPhotoFollowsStrip() async throws {
        guard #available(macOS 15, *) else { return }
        let world = try await TestWorld()
        defer { Task { await world.finish() } }
        let heic = world.file("iphone.heic")
        try Self.hdrHEIC(heic, properties: [
            kCGImagePropertyOrientation as String: 6,
            kCGImagePropertyGPSDictionary as String: [kCGImagePropertyGPSLatitude: 41.38, kCGImagePropertyGPSLatitudeRef: "N"],
            kCGImagePropertyTIFFDictionary as String: [kCGImagePropertyTIFFMake: "Apple", kCGImagePropertyTIFFModel: "iPhone", kCGImagePropertyTIFFOrientation: 6],
            kCGImagePropertyExifDictionary as String: [kCGImagePropertyExifLensModel: "esclop lens"],
        ])
        try #require(ImageInfo.probe(heic)?.hasGainMap == true)
        try #require(Inspect.properties(heic)[kCGImagePropertyGPSDictionary] != nil)
        try #require(Inspect.size(heic)! == (120, 320))
        for format in [OutputFormat.heic, .jpeg] {
            for strip in [true, false] {
                let label = "\(format) strip \(strip)"
                var request = world.request(heic, location: .temporary)
                request.stripMetadata = strip
                request.crop = CropSize(width: 60)
                let result = try await world.engine.convert(heic, to: format, request: request, progress: { _ in })
                let properties = Inspect.properties(result.output)
                let tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
                let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any]
                #expect(ImageInfo.probe(result.output)?.hasGainMap == true, "\(label)")
                #expect(result.steps.contains("Kept the HDR gain map"), "\(label)")
                #expect(Inspect.size(result.output)! == (60, 160), "\(label)")
                #expect(properties[kCGImagePropertyOrientation] as? Int == 1, "\(label)")
                #expect((properties[kCGImagePropertyGPSDictionary] != nil) == !strip, "\(label)")
                #expect((tiff?[kCGImagePropertyTIFFMake] != nil) == !strip, "\(label)")
                #expect((tiff?[kCGImagePropertyTIFFModel] != nil) == !strip, "\(label)")
                #expect((exif?[kCGImagePropertyExifLensModel] != nil) == !strip, "\(label)")
            }
        }
    }
}

@Suite struct VideoArgumentTests {
    func settings(_ codec: VideoEngine.Codec, container: OutputFormat = .mp4) -> VideoEngine.EncodeSettings {
        VideoEngine.EncodeSettings(
            container: container, codec: codec, factor: 50, videoBitrate: nil, filters: [], fpsCap: nil, speed: nil,
            removeAudio: false, audioBitrate: nil, reencodeAudio: false, strip: true, hdr: nil, width: 1280, height: 720
        )
    }

    @Test func videoToolboxFallsBackToSoftware() async throws {
        let world = try await TestWorld()
        defer { Task { await world.finish() } }
        let video = VideoEngine(env: world.engine.env)
        let hardware = video.encoderArgs(settings(.h264VT), softwareFallback: false)
        #expect(hardware.starts(with: ["-c:v", "h264_videotoolbox", "-q:v"]))
        #expect(!hardware.contains("-allow_sw"))
        let software = video.encoderArgs(settings(.h264VT), softwareFallback: true)
        #expect(software.contains("-allow_sw"))
        #expect(software.contains("-b:v"))
        #expect(!software.contains("-q:v"))
        #expect(video.encoderArgs(settings(.hevcVT), softwareFallback: false).contains("hvc1"))
        #expect(video.encoderArgs(settings(.av1), softwareFallback: false).starts(with: ["-c:v", "libsvtav1"]))
        #expect(VideoEngine.atempoChain(0.25) == "atempo=0.5,atempo=0.5000")
        #expect(VideoEngine.atempoChain(2) == "atempo=2.0000")
    }

    @Test func noSoftwareH264WithoutX264() async throws {
        let world = try await TestWorld()
        defer { Task { await world.finish() } }
        let video = VideoEngine(env: world.engine.env)
        let request = OptimisationRequest(sources: [], origin: .cli, videoEncoder: .h264Software)
        let stream = MediaInfo.Video(codec: "h264", width: 640, height: 480, fps: 30)
        let codec = try await video.chooseCodec(container: .mp4, request: request, video: stream)
        let encoders = await FFmpegCapabilities.shared.encoders(tools: .shared)
        #expect(codec == (encoders.contains("libx264") ? .h264x264 : .h264VT))
        let hdr = MediaInfo.Video(codec: "hevc", width: 640, height: 480, fps: 30, colorTransfer: "smpte2084")
        let hdrCodec = try await video.chooseCodec(container: .mp4, request: OptimisationRequest(sources: [], origin: .cli), video: hdr)
        #expect(hdrCodec == .hevcVT)
    }
}

@Suite struct PlacementSafetyTests {
    @Test func fitAlreadyUnderWithATemplateNamingTheSourceLeavesItAlone() async throws {
        let world = try await TestWorld()
        defer { Task { await world.finish() } }
        let png = world.file("small.png")
        try Fixture.png(png)
        let bytes = Inspect.bytes(png)
        for template in ["%d/", "%d/%f", png.path] {
            let result = try await world.engine.fit(png, underBytes: bytes * 2, request: world.request(png, location: .path(template)), progress: { _ in })
            #expect(result.output == png)
            #expect(Inspect.bytes(png) == bytes, "template \(template)")
        }
    }

    @Test func templatesThatResolveToTheSourceAreInPlaceWrites() async throws {
        let world = try await TestWorld()
        defer { Task { await world.finish() } }
        let png = world.file("same.png")
        try Fixture.png(png)
        let result = try await world.engine.optimise(png, request: world.request(png, location: .path("%d/%f")), progress: { _ in })
        #expect(result.output == png)
        #expect(world.backups.entries().count == 1)
        let again = world.file("agent.png")
        try Fixture.png(again)
        await #expect(throws: EsclopError.notPermitted(ResultWriter.agentOverwriteMessage)) {
            try await world.engine.optimise(again, request: world.request(again, origin: .mcp, location: .path("%d/%f.%e")), progress: { _ in })
        }
    }
}

/// What a re-encode carries over, through the Rust engine and ImageIO together.
@Suite(.enabled(if: Harness.hasRealEngine)) struct MetadataCarryTests {
    @Test func aConversionKeepsTheDensityOfAPNGWithoutEXIF() async throws {
        let world = try await TestWorld(realEngine: true)
        defer { Task { await world.finish() } }
        let png = world.file("retina.png")
        let image = try Fixture.gradient(width: 320, height: 240, deep: false, alpha: false)
        try Fixture.write(image, to: png, type: .png, properties: [kCGImagePropertyDPIWidth: 144, kCGImagePropertyDPIHeight: 144])
        // ImageIO also writes the density as EXIF; a screenshot has it in pHYs only.
        let bytes = [UInt8](try Data(contentsOf: png))
        var kept = Array(bytes[0 ..< 8])
        var offset = 8
        while offset + 12 <= bytes.count {
            let length = bytes[offset ..< offset + 4].reduce(0) { $0 << 8 | Int($1) }
            if bytes[offset + 4 ..< offset + 8] != [0x65, 0x58, 0x49, 0x66] { kept += bytes[offset ..< offset + 12 + length] } // eXIf
            offset += 12 + length
        }
        try Data(kept).write(to: png)
        #expect(abs((ImageInfo.probe(png)?.dpi ?? 0) - 144) < 0.5)
        #expect(Data(kept).range(of: Data("eXIf".utf8)) == nil)
        for format in [OutputFormat.webp, .avif] {
            let result = try await world.engine.convert(png, to: format, request: world.request(png, location: .temporary), progress: { _ in })
            #expect(abs((ImageInfo.probe(result.output)?.dpi ?? 0) - 144) < 0.5, "\(format)")
        }
    }

    @Test func uprightPixelsKeepTheXMPWithItsOrientationRewritten() async throws {
        let world = try await TestWorld(realEngine: true)
        defer { Task { await world.finish() } }
        try EsclopSettings.stripMetadata.set(false, in: world.settings)
        let jpeg = world.file("rotated.jpg")
        let metadata = CGImageMetadataCreateMutable()
        CGImageMetadataSetValueWithPath(metadata, nil, "tiff:Orientation" as CFString, "6" as CFString)
        CGImageMetadataSetValueWithPath(metadata, nil, "xmp:Label" as CFString, "Beach" as CFString)
        let destination = try #require(CGImageDestinationCreateWithURL(jpeg as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImageAndMetadata(destination, try Fixture.gradient(width: 320, height: 240, deep: false, alpha: false), metadata, nil)
        #expect(CGImageDestinationFinalize(destination))
        #expect(ImageInfo.probe(jpeg)?.orientation == 6)

        let result = try await world.engine.convert(jpeg, to: .webp, request: world.request(jpeg, location: .temporary), progress: { _ in })
        let source = try #require(CGImageSourceCreateWithURL(result.output as CFURL, nil))
        let carried = try #require(CGImageSourceCopyMetadataAtIndex(source, 0, nil))
        #expect(CGImageMetadataCopyStringValueWithPath(carried, nil, "xmp:Label" as CFString) as String? == "Beach")
        #expect(CGImageMetadataCopyStringValueWithPath(carried, nil, "tiff:Orientation" as CFString) as String? == "1")
        #expect(Inspect.size(result.output)! == (240, 320))
    }

    @Test func aResizedJPEGKeepsItsIPTCBlock() async throws {
        let world = try await TestWorld(realEngine: true)
        defer { Task { await world.finish() } }
        try EsclopSettings.stripMetadata.set(false, in: world.settings)
        let jpeg = world.file("keywords.jpg")
        // 300 dpi: the density repair after the resize rewrites the file through ImageIO too.
        try Fixture.write(try Fixture.gradient(width: 640, height: 480, deep: false, alpha: false), to: jpeg, type: .jpeg, properties: [
            kCGImagePropertyIPTCDictionary: [kCGImagePropertyIPTCKeywords: ["Holiday", "Sea"]],
            kCGImagePropertyDPIWidth: 300, kCGImagePropertyDPIHeight: 300,
        ])
        let iptc = { (url: URL) -> Data? in
            let data = try Data(contentsOf: url)
            return ImageIOCodec.jpegHeaderSegments(data).first { $0.marker == 0xED }.map { data[$0.range] }
        }
        #expect(try iptc(jpeg)?.range(of: Data("Holiday".utf8)) != nil, "the fixture has an APP13 block")
        // A thumbnail resource (0x040C) in the same block shows the uncropped picture: it stays behind.
        var data = try Data(contentsOf: jpeg)
        let block = try #require(ImageIOCodec.jpegHeaderSegments(data).first { $0.marker == 0xED })
        let thumbnail: [UInt8] = Array("8BIM".utf8) + [0x04, 0x0C, 0, 0, 0, 0, 0, 6] + Array("THUMB!".utf8)
        let length = block.range.count - 2 + thumbnail.count
        data.replaceSubrange(block.range.lowerBound + 2 ..< block.range.lowerBound + 4, with: [UInt8(length >> 8), UInt8(length & 0xFF)])
        data.insert(contentsOf: thumbnail, at: block.range.upperBound)
        try data.write(to: jpeg)
        #expect(try iptc(jpeg)?.range(of: Data("THUMB!".utf8)) != nil)
        let result = try await world.engine.downscale(jpeg, factor: 0.5, request: world.request(jpeg, location: .temporary), progress: { _ in })
        #expect(Inspect.size(result.output)! == (320, 240))
        #expect(try iptc(result.output)?.range(of: Data("Holiday".utf8)) != nil)
        #expect(try iptc(result.output)?.range(of: Data("THUMB!".utf8)) == nil)
        #expect(abs((ImageInfo.probe(result.output)?.dpi ?? 0) - 300) < 0.5)
    }

    @Test func aLosslessPassSaysSo() async throws {
        let world = try await TestWorld(realEngine: true)
        defer { Task { await world.finish() } }
        // A second pass over L'Esclop's own JPEG is under the quality ceiling: the engine only
        // re-codes it without loss.
        let jpeg = world.file("photo.jpg")
        try Fixture.jpeg(jpeg, width: 640, height: 480)
        let first = try await world.engine.optimise(jpeg, request: world.request(jpeg, location: .temporary), progress: { _ in })
        #expect(first.steps.contains { $0.hasPrefix("Encoded JPEG at quality") })
        let result = try await world.engine.optimise(first.output, request: world.request(first.output, location: .temporary), progress: { _ in })
        #expect(result.steps.contains("Optimised without loss"), "\(result.steps)")
        #expect(!result.steps.contains { $0.hasPrefix("Encoded JPEG") })
    }

    @Test func aNewImageIsOptimisedWhereItIs() async throws {
        let world = try await TestWorld(realEngine: true)
        defer { Task { await world.finish() } }
        let png = world.file("page-1.png")
        try Fixture.png(png, width: 640, height: 480)
        // A page JPEG is named .jpg; the optimiser writes .jpeg.
        let jpeg = world.file("page-2.jpg")
        try Fixture.jpeg(jpeg, width: 640, height: 480)
        for (page, type) in [(png, UTType.png), (jpeg, .jpeg)] {
            let before = Inspect.bytes(page)
            let made = await world.engine.optimiseNewImage(MadeFile(url: page, version: FileVersion(page)))
            #expect(made.version == FileVersion(page))
            #expect(Inspect.bytes(page) < before, "\(page.lastPathComponent)")
            #expect(Inspect.type(page) == type)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: world.folder.path).filter { $0.hasPrefix("page-") }.sorted() == ["page-1.png", "page-2.jpg"])
    }
}
