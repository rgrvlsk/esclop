// SPDX-License-Identifier: GPL-3.0-or-later
//
// Crops and resizes that the engine writes straight to the final format: the same region, the
// same bytes and the same metadata as through a lossless file in between. Real Rust engine only.

import CoreGraphics
import EsclopCore
@testable import EsclopOptimisers
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers

@Suite(.enabled(if: Harness.hasRealEngine)) struct ImageEditTests {
    /// ImageIO's upright picture, cut to `rect`: what a crop has to show.
    static func reference(_ url: URL, _ rect: CropRect) throws -> CGImage {
        try #require(try ImageIOCodec.uprightImage(url).cropping(to: CGRect(x: rect.x, y: rect.y, width: rect.width, height: rect.height)))
    }

    /// A phone stores a portrait photo turned, with the orientation in its EXIF. A crop names a
    /// region of the picture as it shows, whichever way it is stored.
    @Test(arguments: 1 ... 8) func aCropMeansTheSameRegionInEveryOrientation(orientation: Int) async throws {
        let world = try await TestWorld(realEngine: true)
        defer { Task { await world.finish() } }
        let jpeg = world.file("turned.jpg")
        try Fixture.jpeg(jpeg, width: 321, height: 201, orientation: orientation)
        let (width, height) = orientation < 5 ? (321, 201) : (201, 321)
        #expect(Inspect.size(jpeg)! == (width, height))
        let regions = [
            CropRect(x: 31, y: 97, width: 99, height: 75), // off-centre, odd
            CropRect(x: 0, y: 0, width: 1, height: height), CropRect(x: width - 1, y: 0, width: 1, height: height),
            CropRect(x: 0, y: height - 1, width: width, height: 1),
        ]
        for rect in regions {
            for format in [OutputFormat.jpeg, .png] {
                var request = world.request(jpeg, location: .temporary)
                request.format = format
                let result = try await world.engine.crop(jpeg, to: CropSize(rect: rect), request: request, progress: { _ in })
                #expect(Inspect.size(result.output)! == (rect.width, rect.height))
                #expect(ImageInfo.probe(result.output)?.orientation == 1)
                let difference = Inspect.meanDifference(try Self.reference(jpeg, rect), try ImageIOCodec.uprightImage(result.output))
                #expect(difference < 4, "\(rect) as \(format): mean difference \(difference)")
            }
        }
        let half = try await world.engine.downscale(jpeg, factor: 0.5, request: world.request(jpeg, location: .temporary), progress: { _ in })
        let (w, h) = (Int((Double(width) / 2).rounded()), Int((Double(height) / 2).rounded()))
        #expect(Inspect.size(half.output)! == (w, h))
        let whole = try ImageIOCodec.render(ImageIOCodec.uprightImage(jpeg), crop: nil, width: w, height: h)
        #expect(Inspect.meanDifference(whole, try ImageIOCodec.uprightImage(half.output)) < 4)
    }

    /// One engine call uses the settings of the separate encode: the bytes are the same.
    @Test func writingTheResultAtOnceChangesNoByte() async throws {
        let world = try await TestWorld(realEngine: true)
        defer { Task { await world.finish() } }
        let jpeg = world.file("photo.jpg")
        try Fixture.colourPlaneJPEG(jpeg)
        for factor in [30, 64] {
            let curves = Curves(factor)
            let lossy: [(OutputFormat, String, [String: JSONValue])] = [
                (.jpeg, "convert", ["format": "jpeg", "quality": .int(curves.jpegQuality), "progressive": true]),
                (.webp, "webp.encode", ["quality": .int(curves.conversionQuality), "lossless": false]),
                (.avif, "avif.encode", ["quality": .int(curves.conversionQuality), "speed": .int(factor >= 60 ? 4 : 6)]),
            ]
            // A free crop; one with the full height, then scaled; one with the full width, then scaled.
            let crops: [(CropRect, (Int, Int)?)] = [
                (CropRect(x: 41, y: 13, width: 301, height: 201), nil),
                (CropRect(x: 97, y: 0, width: 333, height: 480), (111, 160)),
                (CropRect(x: 0, y: 51, width: 640, height: 223), (287, 100)),
                (CropRect(x: 41, y: 13, width: 300, height: 200), (150, 100)),
            ]
            for (index, (rect, size)) in crops.enumerated() {
                let lossless: [String: JSONValue] = ["format": "png", "lossy": false]
                var between = world.file("cropped-\(factor)-\(index).png")
                try await world.client.call("crop", input: jpeg, output: between, params: lossless.merging([
                    "x": .int(rect.x), "y": .int(rect.y), "width": .int(rect.width), "height": .int(rect.height),
                ]) { $1 })
                if let size {
                    let resized = world.file("resized-\(factor)-\(index).png")
                    try await world.client.call("resize", input: between, output: resized, params: lossless.merging([
                        "width": .int(size.0), "height": .int(size.1),
                    ]) { $1 })
                    between = resized
                }
                for (format, op, params) in lossy {
                    let separate = world.file("separate-\(factor)-\(index).\(format.fileExtension)")
                    try await world.client.call(op, input: between, output: separate, params: params.merging(["strip": true]) { $1 })
                    var request = world.request(jpeg, location: .temporary)
                    request.format = format
                    request.quality = CompressionQuality(tier: .custom, factor: factor)
                    let crop = CropSize(width: size?.0, rect: rect)
                    let result = try await world.engine.crop(jpeg, to: crop, request: request, progress: { _ in })
                    #expect(Inspect.size(result.output)! == size ?? (rect.width, rect.height))
                    #expect(try Data(contentsOf: result.output) == Data(contentsOf: separate), "\(format) at \(factor), \(rect)")
                }
            }
        }
    }

    /// Crop and resize are one engine call only when that call cuts and scales the same way.
    @Test func aCropAndAResizeAreOneCallOnlyWhenTheyMeanTheSame() {
        let info = ImageInfo(type: .jpeg, width: 640, height: 480, orientation: 1, hasAlpha: false, frameCount: 1, hasGainMap: false, bitDepth: 8)
        func together(_ x: Int, _ y: Int, _ width: Int, _ height: Int, to size: (Int, Int)) -> Bool {
            ImageEngine.cropToSize(CGRect(x: x, y: y, width: width, height: height), of: info, width: size.0, height: size.1) != nil
        }
        #expect(together(97, 0, 333, 480, to: (111, 160)))
        #expect(together(0, 51, 640, 223, to: (287, 100)))
        #expect(!together(41, 13, 300, 200, to: (150, 100)), "touches neither pair of sides")
        #expect(!together(97, 0, 333, 480, to: (111, 150)), "another shape")
        #expect(!together(97, 0, 333, 480, to: (666, 960)), "larger")
    }

    @Test func aTurnedPhotoKeepsOrLosesItsMetadata() async throws {
        let world = try await TestWorld(realEngine: true)
        defer { Task { await world.finish() } }
        let jpeg = world.file("tagged.jpg")
        try Fixture.write(try Fixture.gradient(width: 320, height: 240, deep: false, alpha: false), to: jpeg, type: .jpeg, properties: [
            kCGImageDestinationLossyCompressionQuality: 1.0, kCGImagePropertyOrientation: 6,
            kCGImagePropertyDPIWidth: 300, kCGImagePropertyDPIHeight: 300,
            kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 41.38, kCGImagePropertyGPSLatitudeRef: "N"],
            kCGImagePropertyIPTCDictionary: [kCGImagePropertyIPTCKeywords: ["Sea"]],
        ])
        for strip in [false, true] {
            var request = world.request(jpeg, location: .temporary)
            request.stripMetadata = strip
            let result = try await world.engine.crop(
                jpeg, to: CropSize(rect: CropRect(x: 20, y: 30, width: 120, height: 200)), request: request, progress: { _ in }
            )
            let properties = Inspect.properties(result.output)
            #expect((properties[kCGImagePropertyGPSDictionary] == nil) == strip)
            #expect((properties[kCGImagePropertyIPTCDictionary] == nil) == strip)
            #expect(properties[kCGImagePropertyOrientation] as? Int ?? 1 == 1)
            #expect(ImageInfo.probe(result.output)?.dpi == 300)
            #expect(Inspect.size(result.output)! == (120, 200))
        }
    }

    /// Two edits (a crop, then a resize) keep every frame and its delay, the last one too.
    @Test func aCroppedAndResizedAnimationKeepsItsDelays() async throws {
        let world = try await TestWorld(realEngine: true)
        defer { Task { await world.finish() } }
        let gif = world.file("moving.gif")
        let delays = [0.05, 0.03, 0.25, 0.95]
        let destination = try #require(CGImageDestinationCreateWithURL(gif as CFURL, UTType.gif.identifier as CFString, delays.count, nil))
        for (index, delay) in delays.enumerated() {
            let context = try #require(CGContext(
                data: nil, width: 120, height: 90, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            context.setFillColor(CGColor(red: 0.9, green: 0.3, blue: 0.1, alpha: 1))
            context.fill(CGRect(x: 30 + index * 8, y: 30, width: 30, height: 30))
            CGImageDestinationAddImage(destination, try #require(context.makeImage()), [
                kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: delay],
            ] as CFDictionary)
        }
        try #require(CGImageDestinationFinalize(destination))
        for format in [OutputFormat.webp, .gif] {
            // GIF to GIF is gifsicle's; a GIF made from a WebP goes through the engine twice.
            var source = gif
            var request = world.request(gif, location: .temporary)
            if format == .gif { source = try await world.engine.convert(gif, to: .webp, request: request, progress: { _ in }).output }
            request.format = format
            let result = try await world.engine.crop(
                source, to: CropSize(width: 50, rect: CropRect(x: 10, y: 10, width: 100, height: 70)), request: request, progress: { _ in }
            )
            #expect(Inspect.size(result.output)! == (50, 35))
            #expect(result.steps.contains("Cropped to 100x70") && result.steps.contains("Resized to 50x35"))
            let output = try #require(CGImageSourceCreateWithURL(result.output as CFURL, nil))
            let (dictionary, delay) = format == .gif
                ? (kCGImagePropertyGIFDictionary, kCGImagePropertyGIFUnclampedDelayTime) : (kCGImagePropertyWebPDictionary, kCGImagePropertyWebPUnclampedDelayTime)
            let kept = (0 ..< CGImageSourceGetCount(output)).map { index in
                let properties = CGImageSourceCopyPropertiesAtIndex(output, index, nil) as? [CFString: Any]
                return (properties?[dictionary] as? [CFString: Any])?[delay] as? Double ?? 0
            }
            #expect(kept.count == delays.count && zip(kept, delays).allSatisfy { abs($0 - $1) < 0.001 }, "\(format): \(kept)")
        }
    }
}
