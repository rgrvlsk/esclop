// SPDX-License-Identifier: GPL-3.0-or-later
//
// The metadata a cropped picture may keep, as ImageIO hands it out: EXIF and XMP as one set of
// tags. A picture of the uncropped photo can sit in many of them, so nothing is searched for: the
// known tags go into a new set and everything else stays behind.

import Foundation
import ImageIO

enum CropMetadata {
    /// A prefix, its namespace, and the properties that say who, what, when, where and how, and
    /// their fields. The same list as the engine's (`xmp.rs`).
    static let kept = """
    dc http://purl.org/dc/elements/1.1/ title description creator rights subject date language publisher contributor source identifier type coverage
    xmp http://ns.adobe.com/xap/1.0/ CreateDate ModifyDate MetadataDate CreatorTool Rating Label Nickname
    xmpRights http://ns.adobe.com/xap/1.0/rights/ Marked Owner UsageTerms WebStatement Certificate
    photoshop http://ns.adobe.com/photoshop/1.0/ AuthorsPosition CaptionWriter Category City Country Credit DateCreated Headline Instructions Source State SupplementalCategories TransmissionReference Urgency
    Iptc4xmpCore http://iptc.org/std/Iptc4xmpCore/1.0/xmlns/ AltTextAccessibility ExtDescrAccessibility CountryCode CreatorContactInfo IntellectualGenre Location Scene SubjectCode CiAdrCity CiAdrCtry CiAdrExtadr CiAdrPcode CiAdrRegion CiEmailWork CiTelWork CiUrlWork
    Iptc4xmpExt http://iptc.org/std/Iptc4xmpExt/2008-02-29/ DigitalSourceType Event OrganisationInImageName PersonInImage
    lr http://ns.adobe.com/lightroom/1.0/ hierarchicalSubject
    MicrosoftPhoto http://ns.microsoft.com/photo/1.0/ Rating LastKeywordXMP
    tiff http://ns.adobe.com/tiff/1.0/ Make Model Software Artist Copyright ImageDescription DateTime
    aux http://ns.adobe.com/exif/1.0/aux/ Lens LensInfo LensID LensSerialNumber SerialNumber Firmware OwnerName ImageNumber FlashCompensation
    exifEX http://cipa.jp/exif/1.0/ BodySerialNumber CameraOwnerName Gamma ISOSpeed LensMake LensModel LensSerialNumber LensSpecification PhotographicSensitivity RecommendedExposureIndex SensitivityType StandardOutputSensitivity
    exif http://ns.adobe.com/exif/1.0/ ApertureValue BrightnessValue ColorSpace Contrast CustomRendered DateTimeDigitized DateTimeOriginal DigitalZoomRatio ExifVersion ExposureBiasValue ExposureIndex ExposureMode ExposureProgram ExposureTime FNumber FileSource Flash Fired Return Mode Function RedEyeMode FlashEnergy FlashpixVersion FocalLength FocalLengthIn35mmFilm FocalPlaneResolutionUnit FocalPlaneXResolution FocalPlaneYResolution GainControl ISOSpeedRatings LightSource MaxApertureValue MeteringMode OffsetTime OffsetTimeDigitized OffsetTimeOriginal Saturation SceneCaptureType SceneType SensingMethod Sharpness ShutterSpeedValue SpectralSensitivity SubjectDistance SubjectDistanceRange SubsecTime SubsecTimeDigitized SubsecTimeOriginal UserComment WhiteBalance GPSAltitude GPSAltitudeRef GPSAreaInformation GPSDOP GPSDateStamp GPSDestBearing GPSDestBearingRef GPSDestDistance GPSDestDistanceRef GPSDestLatitude GPSDestLongitude GPSDifferential GPSHPositioningError GPSImgDirection GPSImgDirectionRef GPSLatitude GPSLatitudeRef GPSLongitude GPSLongitudeRef GPSMapDatum GPSMeasureMode GPSProcessingMethod GPSSatellites GPSSpeed GPSSpeedRef GPSStatus GPSTimeStamp GPSTrack GPSTrackRef GPSVersionID
    """

    /// The names of `kept` by namespace.
    private static let names: [String: Set<String>] = Dictionary(uniqueKeysWithValues: kept.split(separator: "\n").map { line in
        let words = line.split(separator: " ").map(String.init)
        return (words[1], Set(words.dropFirst(2)))
    })

    /// The tags of `metadata` a cropped picture may keep. A copy would also take along the maker
    /// note, which no tag shows and where most makers keep a preview, so this starts empty.
    static func filtered(_ metadata: CGImageMetadata) -> CGMutableImageMetadata {
        let result = CGImageMetadataCreateMutable()
        for tag in CGImageMetadataCopyTags(metadata) as? [CGImageMetadataTag] ?? [] {
            guard let tag = filtered(tag), let space = CGImageMetadataTagCopyNamespace(tag), let prefix = CGImageMetadataTagCopyPrefix(tag),
                  let name = CGImageMetadataTagCopyName(tag)
            else { continue }
            CGImageMetadataRegisterNamespaceForPrefix(result, space, prefix, nil)
            CGImageMetadataSetTagWithPath(result, nil, "\(prefix):\(name)" as CFString, tag)
        }
        return result
    }

    /// `tag` made anew from its text, its list of texts or its known fields. nil for a tag that
    /// is not known or has none of those.
    private static func filtered(_ tag: CGImageMetadataTag) -> CGImageMetadataTag? {
        guard isKnown(tag), let space = CGImageMetadataTagCopyNamespace(tag), let prefix = CGImageMetadataTagCopyPrefix(tag),
              let name = CGImageMetadataTagCopyName(tag)
        else { return nil }
        let value: CFTypeRef
        switch CGImageMetadataTagCopyValue(tag) {
        case let text as String where !holdsPicture(text.utf8):
            value = text as CFString
        case let list as [CGImageMetadataTag]:
            let texts = list.filter(isText)
            guard !texts.isEmpty else { return nil }
            value = texts as CFArray
        case let fields as [String: CGImageMetadataTag]:
            let texts = fields.filter { isKnown($0.value) && isText($0.value) }
            guard !texts.isEmpty else { return nil }
            value = texts as CFDictionary
        default:
            return nil
        }
        return CGImageMetadataTagCreate(space, prefix, name, CGImageMetadataTagGetType(tag), value)
    }

    private static func isKnown(_ tag: CGImageMetadataTag) -> Bool {
        guard let space = CGImageMetadataTagCopyNamespace(tag), let name = CGImageMetadataTagCopyName(tag) else { return false }
        return names[space as String]?.contains(name as String) == true
    }

    /// Whether a list item or a field is a text with nothing attached to it but its language.
    private static func isText(_ tag: CGImageMetadataTag) -> Bool {
        guard let text = CGImageMetadataTagCopyValue(tag) as? String, !holdsPicture(text.utf8) else { return false }
        return (CGImageMetadataTagCopyQualifiers(tag) as? [CGImageMetadataTag] ?? []).allSatisfy { qualifier in
            guard CGImageMetadataTagCopyName(qualifier) as String? == "lang", let language = CGImageMetadataTagCopyValue(qualifier) as? String
            else { return false }
            return language.utf8.count <= 35 && language.utf8.allSatisfy { $0 == 0x2D || UnicodeScalar($0).properties.isAlphabetic || (0x30 ... 0x39).contains($0) }
        }
    }

    /// ImageIO's `properties` (the EXIF, GPS, IPTC and TIFF dictionaries, whose keys it knows)
    /// without texts that hold a picture.
    static func filtered(_ properties: [CFString: Any]) -> [CFString: Any] {
        properties.compactMapValues { value in
            switch value {
            case let fields as [CFString: Any]: filtered(fields)
            case let list as [Any]: list.contains { ($0 as? String).map { holdsPicture($0.utf8) } ?? ($0 is Data) } ? nil : list
            case let text as String: holdsPicture(text.utf8) ? nil : text
            case is Data: nil
            default: value
            }
        }
    }

    /// Whether data is, or has in it, a picture as bytes or written out (the engine's `meta.rs` has
    /// the same rule).
    static func holdsPictureBytes(_ data: Data) -> Bool {
        let starts = [
            Data([0xFF, 0xD8, 0xFF]), Data([0x89, 0x50, 0x4E, 0x47]), Data("GIF87a".utf8), Data("GIF89a".utf8), Data("WEBPVP8".utf8),
            Data("ftyp".utf8), Data([0x49, 0x49, 0x2A, 0]), Data([0x4D, 0x4D, 0, 0x2A]),
        ]
        return starts.contains { data.range(of: $0) != nil } || holdsPicture(data)
    }

    /// Whether a text is, or has in it, encoded data of any kind: 80 letters and digits or more in
    /// pieces that are no words (160 in a link, or 64 in one), or 128 characters without a space.
    /// That holds no picture's 60 bytes; a longer list of numbers or checksums goes with it. The
    /// engine has the same rule (`xmp.rs`).
    private static func isEncoded(_ text: some Sequence<UInt8>) -> Bool {
        var run = 0
        let separators = Set(" \t\n\r\u{C},;".utf8)
        for word in text.filter({ $0 != 0 }).split(whereSeparator: separators.contains) {
            let isLink = word.count <= 1024 && (word.starts(with: "http://".utf8) || word.starts(with: "https://".utf8))
            if !isLink, word.count >= 128, word.allSatisfy({ $0 < 0x80 }) { return true }
            if isLink { run = 0 }
            var rest = word
            while let byte = rest.first {
                let piece = rest.prefix { isDigit($0) || isUpper($0) || isLower($0) }
                if isCode(piece) { run += piece.count } else if piece.count > 3 || byte >= 0x80 { run = 0 }
                if run >= (isLink ? 160 : 80) || isLink && piece.count >= 64 { return true }
                // In a link, %C3 is a letter.
                rest = rest.dropFirst(isLink && byte == UInt8(ascii: "%") ? 3 : max(piece.count, 1))
            }
            if isLink { run = 0 }
        }
        return false
    }

    /// Whether letters and digits look like a piece of base64, hex or a list of numbers.
    private static func isCode(_ piece: ArraySlice<UInt8>) -> Bool {
        let lower = piece.contains(where: isLower)
        // "aQ" or "QaQ", not "GoldenHour".
        func isMixed() -> Bool {
            piece.indices.dropFirst().contains { isUpper(piece[$0]) && piece[($0 + 1)...].prefix(while: isLower).count < 2 }
        }
        func repeats() -> Bool {
            piece.indices.dropLast(3).contains { at in piece[at ..< at + 4].allSatisfy { $0 == piece[at] } }
        }
        return !piece.isEmpty && (
            piece.count >= 64 || piece.count >= 16 && !lower
                || piece.count <= 4 && piece.allSatisfy { isDigit($0) || (0x41 ... 0x46).contains($0 & 0xDF) }
                || piece.contains(where: isDigit) || lower && isMixed() || repeats()
        )
    }

    private static func isDigit(_ byte: UInt8) -> Bool { (0x30 ... 0x39).contains(byte) }
    private static func isUpper(_ byte: UInt8) -> Bool { (0x41 ... 0x5A).contains(byte) }
    private static func isLower(_ byte: UInt8) -> Bool { (0x61 ... 0x7A).contains(byte) }

    /// Whether a text is, or has in it, a picture written as base64 (also as in web addresses) or
    /// hex, told by how a JPEG, PNG, WebP, GIF, HEIC, AVIF or TIFF starts, so of any length (the engine's `holds_picture` has the same rule).
    static func holdsPicture(_ text: some Sequence<UInt8>) -> Bool {
        if isEncoded(text) { return true }
        let text = Data(text.filter { $0 != 0 && $0 != 0x20 && !(9 ... 13).contains($0) })
        let lower = Data(text.map { (0x41 ... 0x5A).contains($0) ? $0 | 0x20 : $0 })
        return ["/9j/", "_9j_", "iVBORw0KGgo", "UklGR", "R0lGOD", "Z0eXB", "SUkqA", "TU0AK"].contains { text.range(of: Data($0.utf8)) != nil }
            || ["data:image/", "ffd8ff", "89504e470d0a", "52494646", "47494638", "66747970", "49492a00", "4d4d002a"].contains { lower.range(of: Data($0.utf8)) != nil }
    }
}
