// SPDX-License-Identifier: GPL-3.0-or-later
//
// A crop with its metadata kept must not hand over a small copy of the uncropped picture. The
// fixtures carry one preview in every place a photo can hold one, each a JPEG of its own.

import AppKit
import CoreGraphics
import CoreImage
import EsclopCore
@testable import EsclopOptimisers
import Foundation
import ImageIO
import PDFKit
import Testing
import UniformTypeIdentifiers

/// Where a photo can hold a small copy of itself.
enum Carrier: String, CaseIterable {
    case jfif, jfxx, exif, maker, xmp, xmpPlain, xmpExtended, photoshop, iptc, multiPicture
}

/// A JPEG of a picture whose left half is red and whose right half is blue, with previews of the
/// whole picture in `carriers`. A crop to the right half has no red in it.
struct PreviewedPhoto {
    static let width = 640, height = 480
    /// Inside the blue half, upright or turned.
    static let blueCorner = CropSize(rect: CropRect(x: 330, y: 330, width: 140, height: 140))
    var data = Data()
    var previews: [Carrier: Data] = [:]

    static func halves(width: Int, height: Int) -> CGImage {
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )!
        context.setFillColor(CGColor(srgbRed: 0.9, green: 0.1, blue: 0.1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width / 2, height: height))
        context.setFillColor(CGColor(srgbRed: 0.1, green: 0.1, blue: 0.9, alpha: 1))
        context.fill(CGRect(x: width / 2, y: 0, width: width - width / 2, height: height))
        return context.makeImage()!
    }

    static func encoded(_ image: CGImage, type: UTType = .jpeg) -> Data {
        let data = NSMutableData()
        let destination = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, image, nil)
        _ = CGImageDestinationFinalize(destination)
        return data as Data
    }

    /// Marks each preview, so what survives can be named: a comment right after its first marker.
    static func preview(_ carrier: Carrier) -> Data {
        let mark = Data("PREVIEW-\(carrier.rawValue)-".utf8) + Data(repeating: 0x2D, count: 40)
        var jpeg = encoded(halves(width: 96, height: 72))
        jpeg.insert(contentsOf: Data([0xFF, 0xFE, 0, UInt8(mark.count + 2)]) + mark, at: 2)
        return jpeg
    }

    init(_ carriers: Set<Carrier> = Set(Carrier.allCases), orientation: UInt16 = 1, little: Bool = false, make: String = "TestCam") {
        for carrier in carriers { previews[carrier] = Self.preview(carrier) }
        func be(_ value: Int, _ size: Int) -> Data { Data((0 ..< size).reversed().map { UInt8(value >> ($0 * 8) & 0xFF) }) }
        var segments = Data()
        func segment(_ marker: UInt8, _ body: Data) { segments += Data([0xFF, marker]) + be(body.count + 2, 2) + body }
        // JFIF: a raw RGB thumbnail is part of the header; the mark stands in for its pixels.
        let raw = carriers.contains(.jfif) ? Data("PREVIEW-jfif-".utf8) + Data(repeating: 0x2D, count: 40 * 30 * 3 - 13) : Data()
        segment(0xE0, Data("JFIF\0".utf8) + Data([1, 2, 1, 0, 72, 0, 72, raw.isEmpty ? 0 : 40, raw.isEmpty ? 0 : 30]) + raw)
        if let jfxx = previews[.jfxx] { segment(0xE0, Data("JFXX\0".utf8) + Data([0x10]) + jfxx) }
        segment(0xE1, Data("Exif\0\0".utf8) + Self.exif(orientation: orientation, little: little, make: make, thumbnail: previews[.exif], maker: previews[.maker]))
        segment(0xE1, Data("http://ns.adobe.com/xap/1.0/\0".utf8) + Self.xmp(thumbnail: previews[.xmp], plain: previews[.xmpPlain], extended: previews[.xmpExtended] != nil))
        if let extended = previews[.xmpExtended] {
            let packet = Data("""
            <x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"><rdf:Description rdf:about="" \
            xmlns:GDepth="http://ns.google.com/photos/1.0/depthmap/" GDepth:Data="\(extended.base64EncodedString())"/></rdf:RDF></x:xmpmeta>
            """.utf8)
            segment(0xE1, Data("http://ns.adobe.com/xmp/extension/\0".utf8) + Data(Self.guid.utf8) + be(packet.count, 4) + be(0, 4) + packet)
        }
        // Photoshop: the IPTC record, then the thumbnail resource (28 bytes of header, then a JPEG).
        let caption = Data("Sea".utf8)
        var iptc = Data([0x1C, 2, 0x19, 0, UInt8(caption.count)]) + caption
        if let preview = previews[.iptc] { iptc += Data([0x1C, 2, 0xCA]) + be(preview.count, 2) + preview }
        if iptc.count % 2 == 1 { iptc += Data([0x1C, 2, 0x19, 0, 2]) + Data("Su".utf8) }
        var resources = Data("8BIM".utf8) + Data([4, 4, 0, 0])
        resources += be(iptc.count, 4) + iptc
        if let photoshop = previews[.photoshop] {
            resources += Data("8BIM".utf8) + Data([4, 0x0C, 0, 0])
            for value in [photoshop.count + 28, 1, 96, 72, 288, 288 * 72, photoshop.count] { resources += be(value, 4) }
            resources += Data([0, 24, 0, 1]) + photoshop
            if resources.count % 2 == 1 { resources.append(0) }
        }
        segment(0xED, Data("Photoshop 3.0\0".utf8) + resources)
        let picture = Self.encoded(Self.halves(width: Self.width, height: Self.height))
        let coding = ImageIOCodec.jpegHeaderSegments(picture).last { $0.marker & 0xF0 == 0xE0 }!.range.upperBound
        if let second = previews[.multiPicture] {
            // MPF: offsets count from its byte-order mark, 8 bytes into the segment.
            let length = 2 + 2 + 4 + 8 + 2 + 3 * 12 + 4 + 32
            let base = 2 + segments.count + 8
            let primary = 2 + segments.count + length + (picture.count - coding)
            var mpf = Data("MPF\0MM\0*".utf8) + be(8, 4) + be(3, 2)
            func entry(_ tag: Int, _ kind: Int, _ count: Int, _ value: Data) { mpf += be(tag, 2) + be(kind, 2) + be(count, 4) + value }
            entry(0xB000, 7, 4, Data("0100".utf8))
            entry(0xB001, 4, 1, be(2, 4))
            entry(0xB002, 7, 32, be(50, 4))
            for value in [0, 0x2003_0000, primary, 0, 0, 0x0001_0001, second.count, primary - base, 0] { mpf += be(value, 4) }
            segment(0xE2, mpf)
        }
        data = Data([0xFF, 0xD8]) + segments + picture[coding...] + (previews[.multiPicture] ?? Data())
    }

    /// The same picture as a PNG, with the EXIF and XMP of `data` in their chunks.
    var png: Data {
        var png = Self.encoded(Self.halves(width: Self.width, height: Self.height), type: .png)
        func chunk(_ name: String, _ body: Data) -> Data {
            let named = Data(name.utf8) + body
            func be(_ value: UInt32) -> Data { withUnsafeBytes(of: value.bigEndian) { Data($0) } }
            return be(UInt32(body.count)) + named + be(ImageIOCodec.crc32(named))
        }
        let exif = Self.exif(little: false, thumbnail: previews[.exif], maker: previews[.maker])
        let xmp = Self.xmp(thumbnail: previews[.xmp], plain: previews[.xmpPlain], extended: false)
        // After the signature and IHDR.
        png.insert(contentsOf: chunk("eXIf", exif) + chunk("iTXt", Data("XML:com.adobe.xmp\0\0\0\0\0".utf8) + xmp), at: 33)
        return png
    }

    static let guid = "0123456789ABCDEF0123456789ABCDEF"

    /// Camera, copyright, date, GPS, and the thumbnail in the second directory.
    static func exif(orientation: UInt16 = 1, little: Bool, make: String = "TestCam", thumbnail: Data?, maker: Data?) -> Data {
        func int(_ value: Int, _ size: Int) -> Data {
            let bytes = (0 ..< size).map { UInt8(value >> ($0 * 8) & 0xFF) }
            return Data(little ? bytes : bytes.reversed())
        }
        typealias Entry = (tag: Int, kind: Int, count: Int, value: Data)
        func text(_ tag: Int, _ value: String) -> Entry { (tag, 2, value.utf8.count + 1, Data(value.utf8) + [0]) }
        func directory(_ entries: [Entry], at start: Int, next: Bool) -> Data {
            var data = Data()
            let values = start + 2 + entries.count * 12 + 4
            var out = int(entries.count, 2)
            for entry in entries {
                out += int(entry.tag, 2) + int(entry.kind, 2) + int(entry.count, 4)
                if entry.value.count <= 4 { out += entry.value + Data(count: 4 - entry.value.count); continue }
                out += int(values + data.count, 4)
                data += entry.value + Data(count: entry.value.count % 2)
            }
            return out + int(next ? values + data.count : 0, 4) + data
        }
        func first(_ exif: Int, _ gps: Int) -> [Entry] { [
            text(0x010F, make), text(0x0110, "Model One"), (0x0112, 3, 1, int(Int(orientation), 2)),
            text(0x8298, "Copyright Someone"), (0x8769, 4, 1, int(exif, 4)), (0x8825, 4, 1, int(gps, 4)),
        ] }
        var details = [text(0x9003, "2026:01:02 03:04:05")]
        if let maker { details.append((0x927C, 7, Self.note(make, maker).count, Self.note(make, maker))) }
        let degrees = [41, 1, 22, 1, 48, 1].reduce(into: Data()) { $0 += int($1, 4) }
        let location: [Entry] = [text(1, "N"), (2, 5, 3, degrees), text(3, "E"), (4, 5, 3, degrees)]
        let exifAt = 8 + directory(first(0, 0), at: 8, next: false).count
        let gpsAt = exifAt + directory(details, at: exifAt, next: false).count
        let nextAt = gpsAt + directory(location, at: gpsAt, next: false).count
        var zero = directory(first(exifAt, gpsAt), at: 8, next: false)
        var tail = Data()
        if let thumbnail {
            zero.replaceSubrange(2 + 6 * 12 ..< 2 + 6 * 12 + 4, with: int(nextAt, 4))
            let size = 2 + 3 * 12 + 4
            let entries: [Entry] = [(0x0103, 3, 1, int(6, 2)), (0x0201, 4, 1, int(nextAt + size, 4)), (0x0202, 4, 1, int(thumbnail.count, 4))]
            tail = directory(entries, at: nextAt, next: false) + thumbnail
        }
        var block = Data((little ? "II" : "MM").utf8) + int(42, 2) + int(8, 4)
        for part in [zero, directory(details, at: exifAt, next: false), directory(location, at: gpsAt, next: false), tail] { block += part }
        return block
    }

    /// A maker note holding `preview`, laid out as `make` does.
    static func note(_ make: String, _ preview: Data) -> Data {
        func be(_ value: Int, _ size: Int) -> Data { Data((0 ..< size).reversed().map { UInt8(value >> ($0 * 8) & 0xFF) }) }
        func directory(_ tag: Int, at start: Int) -> Data { be(1, 2) + be(tag, 2) + be(7, 2) + be(preview.count, 4) + be(start + 18, 4) + be(0, 4) + preview }
        switch make {
        case "Apple": return Data("Apple iOS\0\0\u{1}MM".utf8) + directory(0x40, at: 14)
        case "NIKON CORPORATION": return Data("Nikon\0\u{2}\u{10}\0\0MM\0*".utf8) + be(8, 4) + directory(0x11, at: 8)
        default: return Data("TESTCAM\0".utf8) + preview
        }
    }

    static func xmp(thumbnail: Data?, plain: Data?, extended: Bool) -> Data {
        var properties = "<dc:rights><rdf:Alt><rdf:li xml:lang=\"x-default\">Rights Someone</rdf:li></rdf:Alt></dc:rights>"
        if let thumbnail {
            properties += """
            <xmp:Thumbnails><rdf:Alt><rdf:li rdf:parseType="Resource"><xmpGImg:width>96</xmpGImg:width><xmpGImg:height>72</xmpGImg:height>\
            <xmpGImg:format>JPEG</xmpGImg:format><xmpGImg:image>\(thumbnail.base64EncodedString())</xmpGImg:image></rdf:li></rdf:Alt></xmp:Thumbnails>
            """
        }
        var attributes = ""
        if let plain { attributes += " GImage:Mime=\"image/jpeg\" GImage:Data=\"\(plain.base64EncodedString())\"" }
        if extended { attributes += " xmpNote:HasExtendedXMP=\"\(guid)\"" }
        return Data("""
        <?xpacket begin="" id="W5M0MpCehiHzreSzNTczkc9d"?><x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">\
        <rdf:Description rdf:about="" xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:xmp="http://ns.adobe.com/xap/1.0/" \
        xmlns:xmpGImg="http://ns.adobe.com/xap/1.0/g/img/" xmlns:GImage="http://ns.google.com/photos/1.0/image/" \
        xmlns:xmpNote="http://ns.adobe.com/xmp/note/"\(attributes)>\(properties)</rdf:Description></rdf:RDF></x:xmpmeta><?xpacket end="w"?>
        """.utf8)
    }

    /// The previews found in `url`, as they are or in base64, and any that ImageIO hands out.
    func surviving(in url: URL) throws -> [String] {
        let file = try Data(contentsOf: url) + (Xattr.get("com.apple.ResourceFork", at: url) ?? Data())
        var found: [String] = []
        for (carrier, preview) in previews {
            let mark = Data("PREVIEW-\(carrier.rawValue)-".utf8)
            // A base64 slice from the preview's own start, past the marker bytes all of them share.
            let text = preview.base64EncodedData()
            if file.range(of: mark) != nil || file.range(of: text[8 ..< 40]) != nil { found.append(carrier.rawValue) }
        }
        if let shown = Self.embedded(url).map(Self.leftPixel), shown[0] > shown[2] { found.append("ImageIO") }
        return found.sorted()
    }

    /// The thumbnail a viewer finds in `url`, without making one.
    static func embedded(_ url: URL) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options = [kCGImageSourceCreateThumbnailFromImageIfAbsent: false, kCGImageSourceCreateThumbnailFromImageAlways: false]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    /// Red, green and blue of a picture's pixel a tenth in from the left, halfway down.
    static func leftPixel(_ image: CGImage) -> [UInt8] {
        var pixel = [UInt8](repeating: 0, count: 4)
        let context = CGContext(
            data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )!
        context.draw(image, in: CGRect(x: -image.width / 10, y: -image.height / 2, width: image.width, height: image.height))
        return Array(pixel.prefix(3))
    }
}

@Suite(.enabled(if: Harness.hasRealEngine)) struct CropPreviewTests {
    static let formats: [OutputFormat] = [.jpeg, .png, .webp, .avif, .heic, .tiff]

    /// `source` cropped to a corner without red, in `format`.
    static func crop(_ source: URL, to format: OutputFormat, strip: Bool = false, in world: TestWorld) async throws -> URL {
        var request = world.request(source, location: .temporary)
        request.stripMetadata = strip
        request.keepHDR = true
        request.crop = PreviewedPhoto.blueCorner
        return try await world.engine.convert(source, to: format, request: request, progress: { _ in }).output
    }

    /// What people keep metadata for: camera, copyright, date and place.
    static func kept(_ url: URL) -> [String] {
        let properties = Inspect.properties(url)
        let tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
        let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any]
        let gps = properties[kCGImagePropertyGPSDictionary] as? [CFString: Any]
        let place = (gps?[kCGImagePropertyGPSLatitude] as? Double).map { String(format: "%.2f", $0) }
        return [
            tiff?[kCGImagePropertyTIFFModel] as? String, tiff?[kCGImagePropertyTIFFCopyright] as? String,
            exif?[kCGImagePropertyExifDateTimeOriginal] as? String, place,
        ].compactMap { $0 }
    }

    static let everything = ["Model One", "Copyright Someone", "2026:01:02 03:04:05", "41.38"]

    @Test(arguments: [1, 6] as [UInt16], [false, true])
    func aCropKeepsTheMetadataAndNoPreview(orientation: UInt16, little: Bool) async throws {
        let world = try await TestWorld(realEngine: true)
        defer { Task { await world.finish() } }
        let photo = PreviewedPhoto(orientation: orientation, little: little)
        let jpeg = world.file("photo.jpg")
        try photo.data.write(to: jpeg)
        // The fixture is what it says: a photo with all its previews, and those show the red half.
        #expect(try photo.surviving(in: jpeg) == (Carrier.allCases.map(\.rawValue) + ["ImageIO"]).sorted())
        let preview = try #require(photo.previews[.exif].flatMap { CGImageSourceCreateWithData($0 as CFData, nil) }.flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) })
        #expect(PreviewedPhoto.leftPixel(preview)[0] > 200)
        try #require(Self.kept(jpeg) == Self.everything)

        for format in Self.formats {
            let cropped = try await Self.crop(jpeg, to: format, in: world)
            #expect(Inspect.size(cropped)! == (140, 140), "\(format)")
            #expect(try photo.surviving(in: cropped) == [], "\(format)")
            #expect(Self.kept(cropped) == Self.everything, "\(format)")
            if format == .jpeg {
                let iptc = Inspect.properties(cropped)[kCGImagePropertyIPTCDictionary] as? [CFString: Any]
                #expect((iptc?[kCGImagePropertyIPTCKeywords] as? [String])?.contains("Sea") == true)
            }
            let stripped = try await Self.crop(jpeg, to: format, strip: true, in: world)
            #expect(try photo.surviving(in: stripped) == [], "\(format) stripped")
            #expect(Self.kept(stripped) == [], "\(format) stripped")
        }
    }

    /// The EXIF and XMP of the engine's other inputs, and of AVIF, which ImageIO decodes.
    @Test func pngWebPAndAVIFSourcesLoseTheirPreviewsToo() async throws {
        let world = try await TestWorld(realEngine: true)
        defer { Task { await world.finish() } }
        let photo = PreviewedPhoto([.exif, .maker, .xmp, .xmpPlain])
        let png = world.file("photo.png")
        try photo.png.write(to: png)
        var sources = [png]
        for format in [OutputFormat.webp, .avif] {
            var request = world.request(png, location: .temporary)
            request.stripMetadata = false
            sources.append(try await world.engine.convert(png, to: format, request: request, progress: { _ in }).output)
        }
        for source in sources {
            let label = source.pathExtension
            #expect(try Set(photo.surviving(in: source)).isSuperset(of: photo.previews.keys.map(\.rawValue)), "\(label)")
            for format in Self.formats {
                let cropped = try await Self.crop(source, to: format, in: world)
                #expect(try photo.surviving(in: cropped) == [], "\(label) to \(format)")
                #expect(Self.kept(cropped) == Self.everything, "\(label) to \(format)")
            }
        }
    }

    /// ImageIO writes Apple's maker note itself, from HEIC too, and Core Image into an HDR photo.
    @Test func appleMakerNotesStayBehind() async throws {
        let world = try await TestWorld(realEngine: true)
        defer { Task { await world.finish() } }
        let photo = PreviewedPhoto([.exif, .maker], make: "Apple")
        let jpeg = world.file("photo.jpg")
        try photo.data.write(to: jpeg)
        let heic = world.file("photo.heic")
        let input = try #require(CGImageSourceCreateWithURL(jpeg as CFURL, nil))
        let destination = try #require(CGImageDestinationCreateWithURL(heic as CFURL, UTType.heic.identifier as CFString, 1, nil))
        CGImageDestinationAddImageFromSource(destination, input, 0, [kCGImageDestinationEmbedThumbnail: true] as CFDictionary)
        try #require(CGImageDestinationFinalize(destination))
        var sources = [jpeg, heic]
        if #available(macOS 15, *) {
            let hdr = world.file("hdr.jpg")
            try Fixture.hdrPhotoJPEG(hdr)
            var data = try Data(contentsOf: hdr)
            let exif = { (data: Data) in ImageIOCodec.jpegHeaderSegments(data).first { $0.marker == 0xE1 }?.range }
            data.replaceSubrange(try #require(exif(data)), with: photo.data[try #require(exif(photo.data))])
            try data.write(to: hdr)
            try #require(ImageInfo.probe(hdr)?.hasGainMap == true)
            sources.append(hdr)
        }
        for source in sources {
            try #require(try photo.surviving(in: source).contains("maker"), "\(source.lastPathComponent)")
            for format in Self.formats {
                let cropped = try await Self.crop(source, to: format, in: world)
                let label = "\(source.lastPathComponent) to \(format)"
                // The HDR photo is not red and blue: only the marked previews count.
                #expect(try photo.surviving(in: cropped).filter { $0 != "ImageIO" } == [], "\(label)")
                #expect(Self.kept(cropped).first == "Model One", "\(label)")
                if source.lastPathComponent == "hdr.jpg", format == .jpeg || format == .heic {
                    #expect(ImageInfo.probe(cropped)?.hasGainMap == true, "\(label)")
                }
            }
        }
    }

    @Test(.enabled(if: Harness.hasGifsicle)) func aCroppedGIFLosesAnXMPWithAPreviewOnly() async throws {
        let world = try await TestWorld(realEngine: true)
        defer { Task { await world.finish() } }
        for carriers in [[.xmp], []] as [Set<Carrier>] {
            let photo = PreviewedPhoto(carriers)
            let gif = world.file("anim-\(carriers.count).gif")
            try Fixture.gif(gif, frames: 3, size: 500)
            var data = try Data(contentsOf: gif)
            let table = data[10] & 0x80 == 0 ? 0 : 3 << (Int(data[10] & 7) + 1)
            var block = Data([0x21, 0xFF, 0x0B]) + Data("XMP DataXMP".utf8)
            block += PreviewedPhoto.xmp(thumbnail: photo.previews[.xmp], plain: nil, extended: false) + Data([1])
            block += Data((0 ... 255).reversed().map { UInt8($0) }) + Data([0])
            data.insert(contentsOf: block, at: 13 + table)
            try data.write(to: gif)
            let cropped = try await Self.crop(gif, to: .gif, in: world)
            #expect(ImageInfo.probe(cropped)?.frameCount == 3)
            let result = try Data(contentsOf: cropped)
            #expect(result.range(of: Data("NETSCAPE2.0".utf8)) != nil, "still loops")
            #expect((result.range(of: Data("Rights Someone".utf8)) != nil) == carriers.isEmpty)
            #expect(try photo.surviving(in: cropped).filter { $0 != "ImageIO" } == [])
        }
    }

    @Test func damagedIPTCNeitherCrashesNorKeepsAPreview() {
        let keyword: [UInt8] = [0x1C, 2, 0x19, 0, 3] + Array("Sea".utf8)
        let preview: [UInt8] = [0x1C, 2, 0xCA, 0, 4] + [0xFF, 0xD8, 0xFF, 0xE0]
        let object: [UInt8] = [0x1C, 8, 10, 0, 2, 1, 2]
        #expect(ImageIOCodec.iptcWithoutPreview(keyword + preview + object + keyword) == keyword + keyword)
        #expect(ImageIOCodec.iptcWithoutPreview([]) == [])
        for end in 0 ..< (keyword + preview).count {
            let cut = ImageIOCodec.iptcWithoutPreview(Array((keyword + preview).prefix(end)))
            #expect(cut == (end >= keyword.count ? keyword : []))
        }
        // A dataset that says it is longer than the record, and one with an extended length.
        #expect(ImageIOCodec.iptcWithoutPreview(keyword + [0x1C, 2, 0x19, 0x7F, 0xFF, 1]) == keyword)
        #expect(ImageIOCodec.iptcWithoutPreview(keyword + [0x1C, 2, 0xCA, 0x80, 4, 0, 0, 0, 1, 9]) == keyword)
    }

    @Test func onlyLongDataCountsAsAPicture() {
        let data = Data(repeating: 0xA7, count: 600).base64EncodedString()
        let lines = Data(repeating: 0xA7, count: 600).base64EncodedString(options: .lineLength76Characters)
        #expect(ImageIOCodec.holdsPicture(data.utf8))
        #expect(ImageIOCodec.holdsPicture(lines.utf8))
        #expect(!ImageIOCodec.holdsPicture(String(repeating: "The sea from the harbour wall. ", count: 200).utf8))
        #expect(!ImageIOCodec.holdsPicture(String(repeating: "f", count: 128).utf8), "a digest")
        #expect(!ImageIOCodec.holdsPicture("".utf8))
    }

    /// A crop made while converting to PDF was ignored: the page showed the whole picture.
    @Test func aPDFShowsOnlyWhatTheCropKept() async throws {
        let world = try await TestWorld()
        defer { Task { await world.finish() } }
        let photo = world.file("photo.png")
        // Red on the left half, blue on the right.
        let context = try #require(CGContext(
            data: nil, width: 400, height: 200, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 200, height: 200))
        context.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
        context.fill(CGRect(x: 200, y: 0, width: 200, height: 200))
        try Fixture.write(#require(context.makeImage()), to: photo, type: .png, properties: [:])

        var request = world.request(photo, location: .temporary)
        request.crop = CropSize(rect: CropRect(x: 200, y: 0, width: 200, height: 200))
        request.downscale = 0.5
        let result = try await world.engine.convert(photo, to: .pdf, request: request, progress: { _ in })
        #expect(result.width == 100 && result.height == 100)
        let page = try #require(PDFDocument(url: result.output)?.page(at: 0))
        let box = page.bounds(for: .mediaBox)
        #expect(abs(box.width - box.height) < 1, "a square page: \(box)")
        let shown = try #require(page.thumbnail(of: CGSize(width: 50, height: 50), for: .mediaBox).tiffRepresentation.flatMap(NSBitmapImageRep.init))
        for x in stride(from: 2, to: shown.pixelsWide - 2, by: 8) {
            let colour = try #require(shown.colorAt(x: x, y: shown.pixelsHigh / 2)?.usingColorSpace(.sRGB))
            #expect(colour.blueComponent > 0.8 && colour.redComponent < 0.3, "at \(x)")
        }
    }
}
