// SPDX-License-Identifier: GPL-3.0-or-later
//
// An attack on crops: a small marked picture in every place a file can hold one, through every
// path a crop can take. What the crop writes is searched for it, as it is and as text.

import CoreGraphics
import EsclopCore
@testable import EsclopOptimisers
import Foundation
import ImageIO
import PDFKit
import Testing
import UniformTypeIdentifiers

/// A small picture (350 bytes and more: less than any size a filter could go by) with a name in it.
struct MarkedPicture {
    let name: String
    let data: Data
    private var mark: String { String(repeating: "PICTURE-\(name)-", count: 4) }

    init(_ name: String) {
        self.name = name
        let encoded = NSMutableData()
        let destination = CGImageDestinationCreateWithData(encoded, UTType.jpeg.identifier as CFString, 1, nil)!
        let options = [kCGImageDestinationLossyCompressionQuality: 0.1] as CFDictionary
        CGImageDestinationAddImage(destination, PreviewedPhoto.halves(width: 48, height: 36), options)
        _ = CGImageDestinationFinalize(destination)
        var jpeg = encoded as Data
        let comment = Data(String(repeating: "PICTURE-\(name)-", count: 4).utf8)
        jpeg.insert(contentsOf: Data([0xFF, 0xFE, 0, UInt8(comment.count + 2)]) + comment, at: 2)
        data = jpeg
    }

    var base64: String { data.base64EncodedString() }
    var hex: String { data.map { String(format: "%02x", $0) }.joined() }

    /// `base64` broken every `count` characters by `separator`.
    func wrapped(_ count: Int, by separator: String) -> String {
        stride(from: 0, to: base64.count, by: count).map { String(base64.dropFirst($0).prefix(count)) }.joined(separator: separator)
    }

    /// What of the picture is recognisable in a file: its bytes, their hex, and their base64 at
    /// each of the three places a byte can have in it.
    private var traces: [Data] {
        let bytes = Data(mark.utf8)
        let base64 = (0 ..< 3).map { (Data(count: $0) + bytes).base64EncodedData()[8 ..< 40] }
        let hex = bytes.map { String(format: "%02x", $0) }.joined()
        return [bytes.prefix(24)] + base64 + [Data(hex.utf8), Data(hex.uppercased().utf8)]
    }

    /// Whether it is in `file`, or in `Self.text(of: file)`.
    func isIn(_ file: Data, text: Data) -> Bool {
        traces.contains { file.range(of: $0) != nil || text.range(of: $0) != nil }
    }

    /// `file` without the white space, line references and zero bytes that break a text up.
    static func text(of file: Data) -> Data {
        var file = file
        for reference in ["&#xA;", "&#10;", "&#xD;", "&#13;", "&#x20;", "&#32;"] {
            let (code, blank) = (Data(reference.utf8), Data(repeating: 0x20, count: reference.utf8.count))
            var from = file.startIndex
            while let found = file.range(of: code, in: from ..< file.endIndex) {
                file.replaceSubrange(found, with: blank)
                from = found.upperBound
            }
        }
        return Data(file.filter { !(9 ... 13).contains($0) && $0 != 0x20 && $0 != 0 })
    }
}

/// XMP packets with a title and `pictures` in every place and spelling.
enum HostileXMP {
    /// Each with where the picture goes: attributes of the description, or properties in it.
    static let forms: [(name: String, attributes: @Sendable (MarkedPicture) -> String, properties: @Sendable (MarkedPicture) -> String)] = [
        ("thumbnail", { _ in "" }, { thumbnails("xmpGImg:image", $0.base64) }),
        ("lines of 32", { _ in "" }, { thumbnails("xmpGImg:image", $0.wrapped(32, by: "\n")) }),
        ("lines of 7", { _ in "" }, { thumbnails("xmpGImg:image", $0.wrapped(7, by: " \r\n\t")) }),
        ("references", { _ in "" }, { thumbnails("xmpGImg:image", $0.wrapped(32, by: "&#xA;")) }),
        ("CDATA", { _ in "" }, { thumbnails("xmpGImg:image", "<![CDATA[\($0.base64)]]>") }),
        ("another prefix", { _ in "" }, { "<q:Thumbnails xmlns:q=\"http://ns.adobe.com/xap/1.0/\"><q:image>\($0.base64)</q:image></q:Thumbnails>" }),
        ("another case", { _ in "" }, { "<xmp:thumbnails>\($0.base64)</xmp:thumbnails><xmp:THUMBNAILS>\($0.base64)</xmp:THUMBNAILS>" }),
        ("attribute", { "GImage:Data=\"\($0.base64)\"" }, { _ in "" }),
        ("attribute in lines", { "GImage:Data='\($0.wrapped(20, by: "&#10;"))'" }, { _ in "" }),
        ("depth map", { "GDepth:Data=\"\($0.base64)\" GDepth:Mime=\"image/jpeg\"" }, { _ in "" }),
        ("gain map", { _ in "" }, { "<hdrgm:GainMap>\($0.base64)</hdrgm:GainMap>" }),
        ("history", { _ in "" }, { "<xmpMM:History><rdf:Seq><rdf:li xmpMM:parameters=\"\($0.base64)\"/><rdf:li>\($0.base64)</rdf:li></rdf:Seq></xmpMM:History>" }),
        ("unknown", { "own:one=\"\($0.base64)\"" }, { "<own:two>\($0.hex)</own:two>" }),
        ("known name, own namespace", { "own:title=\"\($0.base64)\"" }, { "<own:Rating>\($0.base64)</own:Rating>" }),
        ("attached to a text", { _ in "" }, { "<dc:rights><rdf:Alt><rdf:li xml:lang=\"x-default\" own:one=\"\($0.base64)\">Me</rdf:li></rdf:Alt></dc:rights>" }),
        ("in a known field", { _ in "" }, { "<Core:CreatorContactInfo rdf:parseType=\"Resource\"><Core:own>\($0.base64)</Core:own></Core:CreatorContactInfo>" }),
        ("comment", { _ in "" }, { "<!-- \($0.base64) --><?own \($0.base64)?>" }),
    ]

    private static func thumbnails(_ element: String, _ value: String) -> String {
        "<xmp:Thumbnails><rdf:Alt><rdf:li rdf:parseType=\"Resource\"><xmpGImg:format>JPEG</xmpGImg:format><\(element)>\(value)</\(element)></rdf:li></rdf:Alt></xmp:Thumbnails>"
    }

    static func packet(attributes: String = "", properties: String = "") -> String {
        """
        <?xpacket begin="\u{FEFF}" id="W5M0MpCehiHzreSzNTczkc9d"?><x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">\
        <rdf:Description rdf:about="" xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:xmp="http://ns.adobe.com/xap/1.0/" \
        xmlns:xmpGImg="http://ns.adobe.com/xap/1.0/g/img/" xmlns:GImage="http://ns.google.com/photos/1.0/image/" \
        xmlns:GDepth="http://ns.google.com/photos/1.0/depthmap/" xmlns:hdrgm="http://ns.adobe.com/hdr-gain-map/1.0/" \
        xmlns:xmpMM="http://ns.adobe.com/xap/1.0/mm/" xmlns:Core="http://iptc.org/std/Iptc4xmpCore/1.0/xmlns/" xmlns:own="http://example.com/own/" \
        \(attributes)><dc:title><rdf:Alt><rdf:li xml:lang="x-default">Harbour wall</rdf:li></rdf:Alt></dc:title>\(properties)</rdf:Description></rdf:RDF></x:xmpmeta>\
        <?xpacket end="w"?>
        """
    }
}

/// Files of a picture whose left half is red and whose right half is blue, with marked pictures in
/// every place of the format that takes bytes.
struct HostileFile {
    var data = Data()
    var pictures: [MarkedPicture] = []

    private mutating func picture(_ name: String) -> MarkedPicture {
        let picture = MarkedPicture(name)
        pictures.append(picture)
        return picture
    }

    private static let picture = PreviewedPhoto.halves(width: PreviewedPhoto.width, height: PreviewedPhoto.height)

    static func be(_ value: Int, _ size: Int) -> Data { Data((0 ..< size).reversed().map { UInt8(value >> ($0 * 8) & 0xFF) }) }
    static func le(_ value: Int, _ size: Int) -> Data { Data((0 ..< size).map { UInt8(value >> ($0 * 8) & 0xFF) }) }

    /// EXIF with a thumbnail, a maker note, and tags of no known meaning or the wrong kind.
    private mutating func exif() -> Data {
        var exif = PreviewedPhoto.exif(little: false, thumbnail: picture("exif-thumbnail").data, maker: picture("maker-note").data)
        // A new first directory at the end: the old entries, then the added ones.
        let first = 8, count = Int(exif[first]) << 8 | Int(exif[first + 1])
        let old = exif[first + 2 ..< first + 2 + count * 12], next = exif[first + 2 + count * 12 ..< first + 6 + count * 12]
        let base64 = picture("exif-base64")
        let added: [(tag: Int, kind: Int, value: Data)] = [
            (0xC4A5, 7, picture("exif-unknown").data), (0xEA1C, 2, Data(base64.base64.utf8) + [0]), (0xFDE8, 3, picture("exif-shorts").data),
        ]
        let at = exif.count
        var entries = Data(old), values = Data()
        let valuesAt = at + 2 + (count + added.count) * 12 + 4
        for (tag, kind, value) in added {
            let even = value + Data(count: value.count % 2)
            entries += Self.be(tag, 2) + Self.be(kind, 2)
            entries += Self.be(kind == 3 ? even.count / 2 : value.count, 4) + Self.be(valuesAt + values.count, 4)
            values += even
        }
        exif += Self.be(count + added.count, 2) + entries
        exif += next + values
        exif.replaceSubrange(4 ..< 8, with: Self.be(at, 4))
        return exif
    }

    private mutating func xmp(_ name: String) -> Data {
        let picture = picture(name)
        return Data(HostileXMP.packet(properties: HostileXMP.forms[1].properties(picture)).utf8)
    }

    private mutating func iptc() -> Data {
        let preview = picture("iptc").data, caption = Data(picture("iptc-caption").base64.utf8), other = picture("iptc-unknown").data
        var record = Data([0x1C, 2, 0x19, 0, 3]) + Data("Sea".utf8)
        for (dataset, value) in [(0xCA, preview), (0x78, caption), (0xF0, other)] as [(UInt8, Data)] {
            record += Data([0x1C, 2, dataset]) + Self.be(value.count, 2)
            record += value
        }
        return record
    }

    /// The IPTC record, a thumbnail and a resource of no known meaning, as Photoshop keeps them.
    private mutating func photoshop() -> Data {
        var out = Data()
        let thumbnail = Data(count: 28) + picture("photoshop-thumbnail").data
        for (id, value) in [(0x0404, iptc()), (0x040C, thumbnail), (0x0FA0, picture("photoshop-unknown").data)] {
            out += Data("8BIM".utf8) + Self.be(id, 2) + Data(count: 2)
            out += Self.be(value.count, 4) + value + Data(count: value.count % 2)
        }
        return out
    }

    /// `xmp` replaces the packet, which then is the only place with a picture.
    static func jpeg(xmp: Data? = nil, extended: Data? = nil) -> HostileFile {
        var file = HostileFile()
        var segments = Data()
        func segment(_ marker: UInt8, _ body: Data) { segments += Data([0xFF, marker]) + be(body.count + 2, 2) + body }
        if let xmp {
            segment(0xE1, Data("http://ns.adobe.com/xap/1.0/\0".utf8) + xmp)
            if let extended {
                let head = Data("http://ns.adobe.com/xmp/extension/\0".utf8) + Data(PreviewedPhoto.guid.utf8)
                segment(0xE1, head + be(extended.count, 4) + be(0, 4) + extended)
            }
        } else {
            segment(0xE0, Data("JFXX\0".utf8) + Data([0x10]) + file.picture("jfxx").data)
            segment(0xE1, Data("Exif\0\0".utf8) + file.exif())
            segment(0xE1, Data("http://ns.adobe.com/xap/1.0/\0".utf8) + file.xmp("xmp"))
            segment(0xE2, Data("MPF\0".utf8) + file.picture("mpf").data)
            segment(0xE2, Data("urn:iso:std:iso:ts:21496:-1\0".utf8) + file.picture("gain-map").data)
            for marker in 0xE3 ... 0xEC { segment(UInt8(marker), Data("OWN\0".utf8) + file.picture("app\(marker - 0xE0)").data) }
            segment(0xED, Data("Photoshop 3.0\0".utf8) + file.photoshop())
            segment(0xEF, file.picture("app15").data)
            segment(0xFE, file.picture("comment").data)
        }
        file.data = PreviewedPhoto.encoded(picture)
        // After the JFIF header, which comes first.
        let first = ImageIOCodec.jpegHeaderSegments(file.data)[0].range
        file.data.insert(contentsOf: segments, at: first.upperBound)
        if xmp == nil {
            // A second picture, and a motion photo's video.
            file.data += file.picture("after-the-end").data
            file.data += be(24, 4) + Data("ftypmp42".utf8) + Data(count: 12) + file.picture("motion-video").data
        }
        return file
    }

    static func chunk(_ name: String, _ body: Data) -> Data {
        let named = Data(name.utf8) + body
        return be(body.count, 4) + named + be(Int(ImageIOCodec.crc32(named)), 4)
    }

    static func png(xmp: Data? = nil) -> HostileFile {
        var file = HostileFile()
        var chunks = Data()
        func packed(_ data: Data) -> Data {
            // zlib: a header, stored blocks as they are, the checksum.
            var sums = (a: 1, b: 0)
            for byte in data { sums.a = (sums.a + Int(byte)) % 65521; sums.b = (sums.b + sums.a) % 65521 }
            return Data([0x78, 1, 1]) + le(data.count, 2) + le(~data.count & 0xFFFF, 2) + data + be(sums.b, 2) + be(sums.a, 2)
        }
        let adobe = "XML:com.adobe.xmp\0"
        if let xmp {
            chunks += chunk("iTXt", Data("\(adobe)\0\0\0\0".utf8) + xmp)
        } else {
            chunks += chunk("eXIf", file.exif())
            chunks += chunk("iTXt", Data("\(adobe)\0\0\0\0".utf8) + file.xmp("xmp"))
            chunks += chunk("iTXt", Data("\(adobe)\u{1}\0\0\0".utf8) + packed(file.xmp("xmp-packed")))
            chunks += chunk("iTXt", Data("Title\0\0\0\0\0".utf8) + Data(file.picture("itxt").base64.utf8))
            chunks += chunk("tEXt", Data("Raw profile type exif\0".utf8) + Data(file.picture("text").hex.utf8))
            chunks += chunk("tEXt", Data("Description\0".utf8) + Data(file.picture("text-base64").base64.utf8))
            chunks += chunk("zTXt", Data("Comment\0\0".utf8) + packed(Data(file.picture("ztxt").base64.utf8)))
            chunks += chunk("prVw", file.picture("unknown-chunk").data)
        }
        file.data = PreviewedPhoto.encoded(picture, type: .png)
        file.data.insert(contentsOf: chunks, at: 33) // after the signature and IHDR
        if xmp == nil { file.data += file.picture("after-the-end").data }
        return file
    }

    /// `webp` with a metadata chunk of `png`'s kinds already in it, and more.
    static func webp(from webp: Data, _ pictures: [MarkedPicture]) -> HostileFile {
        var file = HostileFile(data: webp, pictures: pictures)
        let own = file.picture("unknown-chunk").data
        file.data += Data("PRVW".utf8) + le(own.count, 4) + own + Data(count: own.count % 2)
        file.data.replaceSubrange(4 ..< 8, with: le(file.data.count - 8, 4))
        file.data += file.picture("after-the-end").data
        return file
    }

    /// One uncompressed page, with a smaller picture in a directory of its own.
    static func tiff(secondPage: Bool = false) -> HostileFile {
        var file = HostileFile()
        let (width, height) = (PreviewedPhoto.width, PreviewedPhoto.height)
        var pixels = Data(capacity: width * height * 3)
        let line = Data((0 ..< width).flatMap { $0 < width / 2 ? [230, 25, 25] : [25, 25, 230] as [UInt8] })
        for _ in 0 ..< height { pixels += line }
        var body = Data("II".utf8) + le(42, 2) + le(0, 4) + pixels
        typealias Entry = (tag: Int, kind: Int, count: Int, value: Data)
        func directory(_ entries: [Entry], next: Int = 0) -> Int {
            var table = le(entries.count, 2)
            for entry in entries.sorted(by: { $0.tag < $1.tag }) {
                table += le(entry.tag, 2) + le(entry.kind, 2) + le(entry.count, 4)
                if entry.value.count <= 4 { table += entry.value + Data(count: 4 - entry.value.count); continue }
                table += le(body.count, 4)
                body += entry.value + Data(count: entry.value.count % 2)
            }
            let at = body.count
            body += table + le(next, 4)
            return at
        }
        func short(_ tag: Int, _ value: Int) -> Entry { (tag, 3, 1, le(value, 2)) }
        func long(_ tag: Int, _ value: Int) -> Entry { (tag, 4, 1, le(value, 4)) }
        func bytes(_ tag: Int, _ value: Data, kind: Int = 7) -> Entry { (tag, kind, value.count, value) }
        let small = file.picture("sub-image").data
        let smallAt = body.count
        body += small + Data(count: small.count % 2)
        func page(_ kind: Int) -> [Entry] { [
            long(254, kind), short(256, 48), short(257, 36), (258, 3, 3, le(8, 2) + le(8, 2) + le(8, 2)), short(259, 7), short(262, 6),
            long(273, smallAt), short(277, 3), short(278, 36), long(279, small.count),
        ] }
        let sub = directory(page(1))
        let second = secondPage ? directory(page(0)) : 0
        let main: [Entry] = [
            long(254, 0), short(256, width), short(257, height), (258, 3, 3, le(8, 2) + le(8, 2) + le(8, 2)), short(259, 1), short(262, 2),
            bytes(270, Data("Harbour wall\0".utf8), kind: 2), long(273, 8), short(277, 3), short(278, height), long(279, pixels.count), long(330, sub),
            bytes(700, file.xmp("xmp"), kind: 1), bytes(33723, file.iptc()), bytes(34377, file.photoshop(), kind: 1),
            bytes(37724, file.picture("layers").data), bytes(65000, file.picture("unknown-tag").data), bytes(50740, file.picture("dng-private").data, kind: 1),
        ]
        let at = directory(main, next: second)
        body.replaceSubrange(4 ..< 8, with: le(at, 4))
        file.data = body
        return file
    }

    /// A HEIC as ImageIO writes one, with its own thumbnail and as much of `jpeg` as it takes.
    static func heic(at url: URL) throws -> HostileFile {
        var file = HostileFile()
        let hidden = file.picture("xmp")
        let photo = PreviewedPhoto([.exif, .maker], make: "Apple")
        let source = try #require(CGImageSourceCreateWithData(photo.data as CFData, nil))
        let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.heic.identifier as CFString, 1, nil))
        // Built tag by tag: macOS 15 does not read the packet the other formats get.
        func tag(_ space: String, _ prefix: String, _ name: String, _ type: CGImageMetadataType, _ value: CFTypeRef) throws -> CGImageMetadataTag {
            try #require(CGImageMetadataTagCreate(space as CFString, prefix as CFString, name as CFString, type, value))
        }
        let xmp = "http://ns.adobe.com/xap/1.0/", inner = "http://ns.adobe.com/xap/1.0/g/img/"
        let thumbnail = try tag(xmp, "xmp", "Thumbnails", .structure, [
            "format": tag(inner, "xmpGImg", "format", .string, "JPEG" as CFString),
            "image": tag(inner, "xmpGImg", "image", .string, hidden.wrapped(32, by: "\n") as CFString),
        ] as CFDictionary)
        let metadata = CGImageMetadataCreateMutable()
        try #require(CGImageMetadataSetTagWithPath(metadata, nil, "xmp:Thumbnails" as CFString, tag(xmp, "xmp", "Thumbnails", .alternateArray, [thumbnail] as CFArray)))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        var properties = try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        properties[kCGImageDestinationEmbedThumbnail] = true
        CGImageDestinationAddImageAndMetadata(destination, image, metadata, properties as CFDictionary)
        try #require(CGImageDestinationFinalize(destination))
        file.data = try Data(contentsOf: url)
        return file
    }

    static func gif(at url: URL) throws -> HostileFile {
        var file = HostileFile()
        try Fixture.gif(url, frames: 3, size: 500)
        file.data = try Data(contentsOf: url)
        func blocks(_ data: Data) -> Data {
            stride(from: 0, to: data.count, by: 255).reduce(into: Data()) { out, at in
                let part = data.dropFirst(at).prefix(255)
                out += Data([UInt8(part.count)]) + part
            } + [0]
        }
        var extensions = Data([0x21, 0xFF, 0x0B]) + Data("XMP DataXMP".utf8) + file.xmp("xmp") + Data([1])
        extensions += Data((0 ... 255).reversed().map { UInt8($0) }) + Data([0])
        extensions += Data([0x21, 0xFF, 0x0B]) + Data("OWNPREVW1.0".utf8) + blocks(file.picture("application").data)
        extensions += Data([0x21, 0xFE]) + blocks(file.picture("comment").data)
        extensions += Data([0x21, 0xFE]) + blocks(Data(file.picture("comment-base64").base64.utf8))
        let table = file.data[10] & 0x80 == 0 ? 0 : 3 << (Int(file.data[10] & 7) + 1)
        file.data.insert(contentsOf: extensions, at: 13 + table)
        file.data += file.picture("after-the-end").data
        return file
    }

    /// The names of `pictures` found in the file at `url`, and any place of the format in it that
    /// can hold one it should not have.
    static func found(_ pictures: [MarkedPicture], in url: URL) throws -> [String] {
        let data = try Data(contentsOf: url)
        let text = MarkedPicture.text(of: data)
        return pictures.filter { $0.isIn(data, text: text) }.map(\.name) + places(in: data)
    }

    /// Chunks, items and extra data that no crop writes, whatever is in them.
    private static func places(in data: Data) -> [String] {
        func number(_ at: Int, little: Bool) -> Int {
            let bytes = data[at ..< at + 4]
            return (little ? Array(bytes.reversed()) : Array(bytes)).reduce(0) { $0 << 8 | Int($1) }
        }
        var odd: [String] = []
        if data.starts(with: [0x89, 0x50, 0x4E, 0x47]) {
            let known = ["IHDR", "PLTE", "tRNS", "IDAT", "IEND", "pHYs", "iCCP", "sRGB", "gAMA", "cHRM", "cICP", "sBIT", "bKGD", "eXIf", "iTXt"]
            var at = 8
            while at + 12 <= data.count {
                let name = String(decoding: data[at + 4 ..< at + 8], as: UTF8.self), end = at + 12 + number(at, little: false)
                if !known.contains(name) { odd.append("chunk \(name)") }
                // The one text is the XMP, which is not packed.
                if name == "iTXt", !data[(at + 8)...].starts(with: Data("XML:com.adobe.xmp\0\0".utf8)) { odd.append("other text") }
                at = end
                if name == "IEND" { break }
            }
            if at != data.count { odd.append("data after the end") }
        } else if data.starts(with: Data("RIFF".utf8)) {
            var at = 12
            while at + 8 <= data.count {
                let name = String(decoding: data[at ..< at + 4], as: UTF8.self)
                if !["VP8X", "VP8 ", "VP8L", "ALPH", "ANIM", "ANMF", "ICCP", "EXIF", "XMP "].contains(name) { odd.append("chunk \(name)") }
                at += 8 + (number(at + 4, little: true) + 1) / 2 * 2
            }
            if at != data.count { odd.append("data after the end") }
        } else if data.starts(with: [0xFF, 0xD8]) {
            if data.suffix(2) != Data([0xFF, 0xD9]) { odd.append("data after the end") }
        } else if data.dropFirst(4).starts(with: Data("ftyp".utf8)) {
            for name in ["thmb", "auxl"] where data.range(of: Data(name.utf8)) != nil { odd.append("item \(name)") }
        }
        return odd
    }
}

@Suite(.enabled(if: Harness.hasRealEngine)) struct CropPrivacyTests {
    static let sources = ["jpeg", "jpeg turned", "png", "webp", "avif", "heic", "tiff", "gif"]
    static let blue = PreviewedPhoto.blueCorner.rect!

    /// Every way to ask for a crop. The first is the crop alone.
    static let edits: [(name: String, edit: @Sendable (inout OptimisationRequest) -> Void)] = [
        ("crop", { $0.crop = CropSize(rect: blue) }),
        ("inner crop, resized", { $0.crop = CropSize(width: 70, rect: blue) }),
        ("crop, downscaled", { $0.crop = CropSize(rect: blue); $0.downscale = 0.5 }),
        // One call to the engine: the crop spans the picture from top to bottom.
        ("edge crop, resized", { $0.crop = CropSize(width: 60, rect: CropRect(x: 340, y: 0, width: 120, height: 480)) }),
        ("shape", { $0.crop = CropSize(aspectRatio: "1:2") }),
        ("crop, fitted", { $0.crop = CropSize(rect: blue); $0.targetBytes = 60000 }),
        ("smart", { $0.crop = CropSize(width: 100, height: 200, smart: true) }),
    ]

    private static func write(_ name: String, in world: TestWorld) async throws -> (URL, [MarkedPicture]) {
        let url = world.file("source-\(name.filter(\.isLetter)).\(name == "jpeg turned" ? "jpg" : name)")
        var file: HostileFile
        switch name {
        case "jpeg": file = .jpeg()
        case "jpeg turned":
            file = .jpeg()
            // The orientation is the third entry of the directory `PreviewedPhoto.exif` starts with.
            let entry = Data([1, 0x12, 0, 3, 0, 0, 0, 1, 0, 1])
            while let at = file.data.range(of: entry) { file.data[at.upperBound - 1] = 6 }
        case "png": file = .png()
        case "tiff": file = .tiff()
        case "heic": file = try .heic(at: url)
        case "gif": file = try .gif(at: url)
        default:
            // Converted whole, with everything the engine carries.
            let png = world.file("whole.png")
            let whole = HostileFile.png()
            try whole.data.write(to: png)
            var request = world.request(png, location: .temporary)
            request.stripMetadata = false
            let converted = try Data(contentsOf: await world.engine.convert(png, to: name == "webp" ? .webp : .avif, request: request, progress: { _ in }).output)
            let text = MarkedPicture.text(of: converted)
            let carried = whole.pictures.filter { $0.isIn(converted, text: text) }
            try #require(carried.contains { $0.name == "xmp" } && carried.contains { $0.name == "exif-thumbnail" })
            file = name == "webp" ? .webp(from: converted, carried) : HostileFile(data: converted, pictures: carried)
        }
        try file.data.write(to: url)
        let text = MarkedPicture.text(of: file.data)
        for picture in file.pictures { try #require(picture.isIn(file.data, text: text), "\(name) holds \(picture.name)") }
        return (url, file.pictures)
    }

    @Test(arguments: sources) func noCropCarriesAPicture(source: String) async throws {
        try await Self.attack(source, edits: Self.edits)
    }

    private static func attack(_ source: String, edits: [(name: String, edit: @Sendable (inout OptimisationRequest) -> Void)]) async throws {
        if source == "gif", !Harness.hasGifsicle { return }
        let world = try await TestWorld(realEngine: true)
        defer { Task { await world.finish() } }
        let (url, pictures) = try await Self.write(source, in: world)
        let formats: [OutputFormat] = source == "gif" ? [.gif, .webp] : [.jpeg, .png, .webp, .avif, .heic, .tiff, .pdf]
        for format in formats {
            for (index, edit) in edits.enumerated() {
                if format == .pdf, edit.name == "crop, fitted" { continue }
                for strip in index == 0 ? [false, true] : [false] {
                    var request = world.request(url, location: .temporary)
                    request.format = format
                    request.stripMetadata = strip
                    edit.edit(&request)
                    let label = "\(source) to \(format), \(edit.name)\(strip ? ", stripped" : "")"
                    let result: OptimisationResult
                    do {
                        result = try await world.engine.optimise(url, request: request, progress: { _ in })
                    } catch {
                        Issue.record("\(label): \(error)")
                        continue
                    }
                    let left = try HostileFile.found(pictures, in: result.output)
                    #expect(left == [], "\(label)")
                    if edit.name.hasPrefix("crop"), source != "gif", let shown = PreviewedPhoto.embedded(result.output) {
                        let pixel = PreviewedPhoto.leftPixel(shown)
                        #expect(pixel[0] < pixel[2], "\(label): a thumbnail shows the red half")
                    }
                }
            }
        }
    }

    /// How each kind of picture starts, as text and as bytes. The engine's test has the same list.
    @Test func aPictureOfAnyKindIsKnownByItsStart() {
        let starts: [(String, [UInt8])] = [
            ("JPEG", [0xFF, 0xD8, 0xFF, 0xE0, 0, 16]), ("PNG", [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]),
            ("GIF87a", Array("GIF87a".utf8) + [48, 0]), ("GIF89a", Array("GIF89a".utf8) + [48, 0]),
            ("WebP", Array("RIFF".utf8) + [9, 8, 7, 0] + Array("WEBPVP8 ".utf8)), ("HEIC", [0, 0, 0, 24] + Array("ftypheic".utf8)),
            ("AVIF", [0, 0, 0, 32] + Array("ftypavif".utf8)), ("TIFF", [0x49, 0x49, 0x2A, 0, 8, 0, 0, 0]), ("TIFF, big-endian", [0x4D, 0x4D, 0, 0x2A, 0, 0, 0, 8]),
        ]
        for (name, bytes) in starts {
            let base64 = Data(bytes + [0, 0, 0, 0]).base64EncodedString()
            let hex = bytes.map { String(format: "%02x", $0) }.joined()
            for text in [base64, base64.replacingOccurrences(of: "/", with: "_"), hex, hex.uppercased()] {
                #expect(CropMetadata.holdsPicture("A note: \(text)".utf8), "\(name): \(text)")
            }
            #expect(CropMetadata.holdsPictureBytes(Data("A note: ".utf8) + bytes), "\(name)")
        }
        // Of any other kind, a BMP here. The engine's test has the same lists.
        let line = "Qk02AAAAAAAAADYAAAAoAAAAIAAAABIAAAABABgAAAAAAMAGAAATCwAAEwsAAAAAAAAAAAAAGRnmGRnmGRnm"
        let hex = "42 4d 36 00 00 00 00 00 36 00 00 00 28 00 00 00 20 00 00 00 12 00 00 00 01 00 18 00 00 00 00 00 c0 06 19 e6 19 e6 19 e6"
        func spaced(_ count: Int, _ separator: String) -> String {
            stride(from: 0, to: line.count, by: count).map { String(line.dropFirst($0).prefix(count)) }.joined(separator: separator)
        }
        for text in [
            line, "Preview: \(line)", "Vista prèvia:\(line)", "プレビュー：\(line)", "[\(spaced(9, "/"))]", spaced(40, "\n"), spaced(20, " "), hex, hex.replacingOccurrences(of: " ", with: ", "),
            hex.replacingOccurrences(of: " ", with: ""), String(repeating: "\\x42\\x4d\\x36", count: 12), "https://example.com/\(line)",
        ] { #expect(CropMetadata.holdsPicture(text.utf8), "\(text)") }
        for text in [
            "Harbour wall at dusk, seen from the old customs house. Photographed 2026-01-02 03:04:05 +0100.",
            "Donaudampfschifffahrtsgesellschaftskapitän Rechtsschutzversicherungsgesellschaften",
            "https://creativecommons.org/licenses/by-nc-sa/4.0/deed.ca?utm_source=lesclop&ref=caption",
            "3F2504E0-4F89-11D3-9A0C-0305E82C3301", "IMG_2026_0102_030405_Barcelona_Port-Vell_edited-3.jpg",
            "https://example.com/2026/01/02/the-harbour-wall-at-dusk-as-seen-from-the-old-customs-house-and-why-it-was-never-finished",
            "https://ca.wikipedia.org/wiki/%E6%B8%AF%E3%81%AE%E5%A3%81%E3%81%AE%E5%A4%95%E6%9A%AE%E3%82%8C%E3%81%AE%E9%A2%A8%E6%99%AF",
            "#BarcelonaHarbour #SunsetLovers #TravelPhotography #StreetPhotography #GoldenHour #OldTownWalks",
            "41.38, 2.17; 12 31 2026 10 20 30; ISO 100 f/2.8 1/250 s 35 mm",
            "NASA ESA CSA STSCI WEBB HUBBLE CHANDRA SPITZER KEPLER TESS CASSINI HUYGENS GALILEO",
            "港の壁の夕暮れ、古い税関から見た風景。写真は二〇二六年一月二日に撮影されました。港の壁の夕暮れ、古い税関から見た風景。",
        ] { #expect(!CropMetadata.holdsPictureBytes(Data(text.utf8)), "\(text)") }
        for text in ["Harbour wall at dusk, 2026-01-02 03:04", "GIF, RIFF and TIFF", "Barcelona 41.38, 2.17"] {
            #expect(!CropMetadata.holdsPictureBytes(Data(text.utf8)), "\(text)")
        }
    }

    /// Every spelling, in the two containers whose metadata ImageIO copies too and in WebP.
    @Test func noSpellingOfXMPCarriesAPicture() async throws {
        let world = try await TestWorld(realEngine: true)
        defer { Task { await world.finish() } }
        var packets: [(name: String, MarkedPicture, Data, extended: Data?)] = HostileXMP.forms.map { form in
            let picture = MarkedPicture("x")
            return (form.name, picture, Data(HostileXMP.packet(attributes: form.attributes(picture), properties: form.properties(picture)).utf8), nil)
        }
        let picture = MarkedPicture("x")
        let plain = HostileXMP.packet(attributes: "GImage:Data=\"\(picture.base64)\"")
        packets.append(("UTF-16", picture, plain.data(using: .utf16)!, nil))
        packets.append(("not well formed", picture, Data(plain.replacingOccurrences(of: "</rdf:RDF>", with: "").utf8), nil))
        packets.append(("own entity", picture, Data("<!DOCTYPE x [<!ENTITY own \"\(picture.base64)\">]>\(plain)".utf8), nil))
        let link = HostileXMP.packet(attributes: "xmlns:xmpNote=\"http://ns.adobe.com/xmp/note/\" xmpNote:HasExtendedXMP=\"\(PreviewedPhoto.guid)\"")
        packets.append(("extended", picture, Data(link.utf8), Data(plain.utf8)))

        for (index, packet) in packets.enumerated() {
            var files = [("jpg", HostileFile.jpeg(xmp: packet.2, extended: packet.extended))]
            if packet.extended == nil { files.append(("png", .png(xmp: packet.2))) }
            for (ext, file) in files {
                let url = world.file("\(index).\(ext)")
                try file.data.write(to: url)
                try #require(packet.1.isIn(file.data, text: MarkedPicture.text(of: file.data)), "\(packet.name)")
                for format in [OutputFormat.jpeg, .png, .webp] {
                    var request = world.request(url, location: .temporary)
                    request.stripMetadata = false
                    request.crop = CropSize(rect: Self.blue)
                    let output = try await world.engine.convert(url, to: format, request: request, progress: { _ in }).output
                    #expect(try HostileFile.found([packet.1], in: output) == [], "\(packet.name), \(ext) to \(format)")
                    if !["UTF-16", "not well formed", "own entity"].contains(packet.name) {
                        let kept = try Data(contentsOf: output).range(of: Data("Harbour wall".utf8)) != nil
                        #expect(kept, "\(packet.name), \(ext) to \(format): the title stays")
                    }
                }
            }
        }
    }

    /// A gain map is a picture too: what is left of it shows the crop, not the whole photo.
    @Test func aGainMapIsCroppedWithItsPhoto() async throws {
        guard #available(macOS 15, *) else { return }
        let world = try await TestWorld(realEngine: true)
        defer { Task { await world.finish() } }
        let photo = world.file("hdr.jpg")
        try Fixture.hdrPhotoJPEG(photo)
        try #require(ImageInfo.probe(photo)?.hasGainMap == true)
        for format in [OutputFormat.jpeg, .heic, .png, .webp, .avif, .tiff] {
            for keepHDR in [true, false] {
                var request = world.request(photo, location: .temporary)
                request.stripMetadata = false
                request.keepHDR = keepHDR
                request.crop = CropSize(rect: CropRect(x: 400, y: 20, width: 100, height: 400))
                let output = try await world.engine.convert(photo, to: format, request: request, progress: { _ in }).output
                let source = try #require(CGImageSourceCreateWithURL(output as CFURL, nil))
                let types = [kCGImageAuxiliaryDataTypeHDRGainMap, kCGImageAuxiliaryDataTypeISOGainMap]
                let maps = types.compactMap { CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, 0, $0) as? [CFString: Any] }
                #expect(maps.isEmpty == !(keepHDR && (format == .jpeg || format == .heic)), "\(format), keep HDR \(keepHDR)")
                for map in maps {
                    let size = try #require(map[kCGImageAuxiliaryDataInfoDataDescription] as? [CFString: Any])
                    let width = try #require(size[kCGImagePropertyWidth] as? Double ?? size["Width" as CFString] as? Double)
                    let height = try #require(size[kCGImagePropertyHeight] as? Double ?? size["Height" as CFString] as? Double)
                    #expect(abs(width / height - 0.25) < 0.05, "\(format): the gain map is \(width) x \(height)")
                }
            }
        }
    }

    /// A second page is a second picture: the file is left as it is instead of losing one.
    @Test func aCropLeavesFilesOfSeveralPagesAlone() async throws {
        let world = try await TestWorld(realEngine: true)
        defer { Task { await world.finish() } }
        let tiff = world.file("pages.tiff")
        let data = HostileFile.tiff(secondPage: true).data
        try data.write(to: tiff)
        var request = world.request(tiff)
        request.crop = CropSize(rect: Self.blue)
        await #expect(throws: ImageEngine.keepsOnlyOneFrame) {
            try await world.engine.optimise(tiff, request: request, progress: { _ in })
        }
        #expect(try Data(contentsOf: tiff) == data)
    }
}
