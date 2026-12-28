// SPDX-License-Identifier: GPL-3.0-or-later
//
// Looks at files with Apple's own decoders and knows nothing of L'Esclop. One JSON object per
// line in, one per line out, in the same order.
//
//   {"do":"pair","a":…,"b":…,"source":…,"region":[x,y,w,h]}   two results, and each against the source
//   {"do":"info","a":…}                                       size, metadata, colour, frames
//   {"do":"pdf","a":…,"b":…,"source":…,"pages":[1,9],"dpi":100}

import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import PDFKit

let space = CGColorSpace(name: CGColorSpace.displayP3)!

struct Pixels {
    var width: Int, height: Int
    var data: [UInt8]   // RGBA over white, Display P3
}

func draw(_ width: Int, _ height: Int, _ body: (CGContext) -> Void) -> Pixels {
    var data = [UInt8](repeating: 255, count: width * height * 4)
    data.withUnsafeMutableBytes { buffer in
        let context = CGContext(
            data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: space,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )!
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.interpolationQuality = .high
        body(context)
    }
    return Pixels(width: width, height: height, data: data)
}

func open(_ path: String) -> CGImageSource? { CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) }

/// A frame the right way up, as every viewer shows it.
func upright(_ source: CGImageSource, frame: Int = 0) -> CGImage? {
    let properties = CGImageSourceCopyPropertiesAtIndex(source, frame, nil) as? [CFString: Any] ?? [:]
    let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
    guard orientation != 1 else { return CGImageSourceCreateImageAtIndex(source, frame, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) }
    let side = max(properties[kCGImagePropertyPixelWidth] as? Int ?? 0, properties[kCGImagePropertyPixelHeight] as? Int ?? 0)
    return CGImageSourceCreateThumbnailAtIndex(source, frame, [
        kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceThumbnailMaxPixelSize: side,
    ] as CFDictionary)
}

func pixels(_ image: CGImage) -> Pixels {
    draw(image.width, image.height) { $0.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height)) }
}

/// `region` (top left origin) of `image` at `width` x `height`.
func pixels(_ image: CGImage, region: CGRect, width: Int, height: Int) -> Pixels? {
    guard let part = image.cropping(to: region) else { return nil }
    return draw(width, height) { $0.draw(part, in: CGRect(x: 0, y: 0, width: width, height: height)) }
}

func half(_ p: Pixels) -> Pixels {
    let w = p.width / 2, h = p.height / 2
    guard w > 0, h > 0 else { return p }
    var out = [UInt8](repeating: 255, count: w * h * 4)
    p.data.withUnsafeBufferPointer { s in
        out.withUnsafeMutableBufferPointer { d in
            for y in 0 ..< h { for x in 0 ..< w { for c in 0 ..< 3 {
                let i = (y * 2 * p.width + x * 2) * 4 + c
                d[(y * w + x) * 4 + c] = UInt8((Int(s[i]) + Int(s[i + 4]) + Int(s[i + p.width * 4]) + Int(s[i + p.width * 4 + 4]) + 2) / 4)
            } } }
        }
    }
    return Pixels(width: w, height: h, data: out)
}

/// PSNR over RGB, SSIM of the luma in 8x8 blocks, the mean shift of each channel, the largest
/// difference and how many pixels differ at all.
func compare(_ a: Pixels, _ b: Pixels) -> [String: Any] {
    guard a.width == b.width, a.height == b.height else { return ["sameSize": false] }
    var square = 0.0, largest = 0, differing = 0, shift = [0, 0, 0]
    var ssim = 0.0, blocks = 0
    a.data.withUnsafeBufferPointer { p in
        b.data.withUnsafeBufferPointer { q in
            var sum = 0
            for i in 0 ..< a.width * a.height {
                var differs = false
                for c in 0 ..< 3 {
                    let d = Int(p[i * 4 + c]) - Int(q[i * 4 + c])
                    if d != 0 { sum += d * d; shift[c] += d; largest = max(largest, abs(d)); differs = true }
                }
                if differs { differing += 1 }
            }
            square = Double(sum) / Double(a.width * a.height * 3)
            func luma(_ r: UnsafeBufferPointer<UInt8>, _ i: Int) -> Double { Double(54 * Int(r[i]) + 183 * Int(r[i + 1]) + 19 * Int(r[i + 2])) / 256 }
            for y in stride(from: 0, through: a.height - 8, by: 8) {
                for x in stride(from: 0, through: a.width - 8, by: 8) {
                    var sa = 0.0, sb = 0.0, saa = 0.0, sbb = 0.0, sab = 0.0
                    for v in 0 ..< 8 { for u in 0 ..< 8 {
                        let i = ((y + v) * a.width + x + u) * 4
                        let m = luma(p, i), n = luma(q, i)
                        sa += m; sb += n; saa += m * m; sbb += n * n; sab += m * n
                    } }
                    let ma = sa / 64, mb = sb / 64, va = saa / 64 - ma * ma, vb = sbb / 64 - mb * mb, cov = sab / 64 - ma * mb
                    ssim += (2 * ma * mb + 6.5025) * (2 * cov + 58.5225) / ((ma * ma + mb * mb + 6.5025) * (va + vb + 58.5225))
                    blocks += 1
                }
            }
        }
    }
    let count = Double(a.width * a.height)
    return [
        "sameSize": true, "psnr": square == 0 ? 99.0 as Double : 10 * log10(255 * 255 / square), "ssim": blocks == 0 ? 1.0 as Double : ssim / Double(blocks),
        "largest": largest, "differing": Double(differing) / count, "shift": shift.map { Double($0) / count },
    ]
}

func info(_ path: String) -> [String: Any] {
    guard let source = open(path), let type = CGImageSourceGetType(source) as String? else { return ["readable": false] }
    let p = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] ?? [:]
    let whole = CGImageSourceCopyProperties(source, nil) as? [CFString: Any] ?? [:]
    let exif = p[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:], tiff = p[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
    let count = CGImageSourceGetCount(source)
    var out: [String: Any] = [
        "type": type, "frames": count, "orientation": p[kCGImagePropertyOrientation] as? Int ?? 1,
        "exif": exif.count, "date": exif[kCGImagePropertyExifDateTimeOriginal] as? String ?? "", "model": tiff[kCGImagePropertyTIFFModel] as? String ?? "",
        "gps": p[kCGImagePropertyGPSDictionary] != nil, "profile": p[kCGImagePropertyProfileName] as? String ?? "",
        "dpi": p[kCGImagePropertyDPIWidth] as? Double ?? 0, "hasAlpha": p[kCGImagePropertyHasAlpha] as? Bool ?? false,
        "gainMap": CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, 0, kCGImageAuxiliaryDataTypeHDRGainMap) != nil
            || CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, 0, kCGImageAuxiliaryDataTypeISOGainMap) != nil,
        "width": p[kCGImagePropertyPixelWidth] as? Int ?? 0, "height": p[kCGImagePropertyPixelHeight] as? Int ?? 0,
        "bytes": (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int) ?? 0,
    ]
    // The camera's own small copy: after a crop it would still show the whole picture.
    if let small = CGImageSourceCreateThumbnailAtIndex(source, 0, [
        kCGImageSourceCreateThumbnailFromImageAlways: false, kCGImageSourceCreateThumbnailFromImageIfAbsent: false,
    ] as CFDictionary), max(small.width, small.height) <= 1024, small.width != p[kCGImagePropertyPixelWidth] as? Int { out["thumbnail"] = [small.width, small.height] }
    if count > 1 {
        let keys: [(CFString, CFString, CFString, CFString)] = [
            (kCGImagePropertyWebPDictionary, kCGImagePropertyWebPUnclampedDelayTime, kCGImagePropertyWebPDelayTime, kCGImagePropertyWebPLoopCount),
            (kCGImagePropertyGIFDictionary, kCGImagePropertyGIFUnclampedDelayTime, kCGImagePropertyGIFDelayTime, kCGImagePropertyGIFLoopCount),
        ]
        var total = 0.0
        for frame in 0 ..< count {
            let f = CGImageSourceCopyPropertiesAtIndex(source, frame, nil) as? [CFString: Any] ?? [:]
            for (dictionary, unclamped, delay, _) in keys {
                if let d = f[dictionary] as? [CFString: Any] { total += d[unclamped] as? Double ?? d[delay] as? Double ?? 0 }
            }
        }
        out["duration"] = total
        for (dictionary, _, _, loop) in keys { if let d = whole[dictionary] as? [CFString: Any], let n = d[loop] as? Int { out["loop"] = n } }
    }
    if let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary),
       CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete { out["readable"] = image.width > 0 } else { out["readable"] = false }
    return out
}

/// The frame on screen at `time`: files may merge or split frames that look the same.
func frame(at time: Double, _ source: CGImageSource) -> Int {
    var total = 0.0
    let count = CGImageSourceGetCount(source)
    for index in 0 ..< count {
        let f = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any] ?? [:]
        let d = f[kCGImagePropertyWebPDictionary] as? [CFString: Any] ?? f[kCGImagePropertyGIFDictionary] as? [CFString: Any] ?? [:]
        total += d[kCGImagePropertyWebPUnclampedDelayTime] as? Double ?? d[kCGImagePropertyGIFUnclampedDelayTime] as? Double ?? 0
        if total > time + 0.0005 { return index }
    }
    return count - 1
}

/// A running mean of PSNR, SSIM and the size of each channel's shift.
func mix(_ new: [String: Any], into old: inout [String: Any], count: Double) {
    guard let psnr = new["psnr"] as? Double, let ssim = new["ssim"] as? Double, let shift = new["shift"] as? [Double] else { return }
    let share = 1 / count
    old["psnr"] = (old["psnr"] as? Double ?? 0) * (1 - share) + psnr * share
    old["ssim"] = (old["ssim"] as? Double ?? 0) * (1 - share) + ssim * share
    old["shift"] = zip(old["shift"] as? [Double] ?? [0, 0, 0], shift).map { $0 * (1 - share) + abs($1) * share }
}

func pair(_ line: [String: Any]) -> [String: Any] {
    guard let pathA = line["a"] as? String, let pathB = line["b"] as? String, let a = open(pathA), let b = open(pathB) else { return ["error": "missing"] }
    var out: [String: Any] = ["infoA": info(pathA), "infoB": info(pathB)]
    let source = (line["source"] as? String).flatMap(open)
    let duration = (out["infoB"] as! [String: Any])["duration"] as? Double ?? 0
    let times: [Double?] = CGImageSourceGetCount(b) > 1 ? (0 ..< 12).map { (Double($0) + 0.3) / 12 * duration } : [nil]
    // The same bytes: nothing to compare.
    if line["same"] as? Bool == true { return out }
    var worst: [String: Any] = [:], againstA: [String: Any] = [:], againstB: [String: Any] = [:], judged = 0.0
    for time in times {
        autoreleasepool {
            guard let one = upright(a, frame: time.map { frame(at: $0, a) } ?? 0), let two = upright(b, frame: time.map { frame(at: $0, b) } ?? 0) else { worst["error"] = "undecodable"; return }
            var p = pixels(one), q = pixels(two)
            let between = compare(p, q)
            if worst["psnr"] == nil || (between["psnr"] as? Double ?? -1) < (worst["psnr"] as? Double ?? 0) { worst = between }
            guard let source, let original = upright(source, frame: time.map { frame(at: $0, source) } ?? 0) else { return }
            let r = line["region"] as? [Double]
            let region = r.map { CGRect(x: $0[0], y: $0[1], width: $0[2], height: $0[3]) } ?? CGRect(x: 0, y: 0, width: original.width, height: original.height)
            if var want = pixels(original, region: region, width: q.width, height: q.height) {
                // Half size where the picture is large: noise a camera left is not what is judged.
                if line["halve"] as? Bool == true { p = half(p); q = half(q); want = half(want) }
                let first = p.width == want.width ? compare(p, want) : [:], second = compare(q, want)
                // Of an animation, the mean of the frames: single ones go either way.
                judged += 1
                mix(first, into: &againstA, count: judged)
                mix(second, into: &againstB, count: judged)
            }
        }
    }
    out["ab"] = worst
    if !againstA.isEmpty { out["a"] = againstA }
    if !againstB.isEmpty { out["b"] = againstB }
    return out
}

func pdf(_ line: [String: Any]) -> [String: Any] {
    func document(_ key: String) -> PDFDocument? { (line[key] as? String).flatMap { PDFDocument(url: URL(fileURLWithPath: $0)) } }
    guard let b = document("b") else { return ["error": "PDFKit cannot open it"] }
    let a = document("a"), source = document("source"), dpi = line["dpi"] as? Double ?? 100
    func render(_ document: PDFDocument?, _ number: Int) -> Pixels? {
        guard let page = document?.page(at: number - 1) else { return nil }
        let box = page.bounds(for: .cropBox), turned = page.rotation % 180 != 0
        let scale = min(dpi / 72, 2400 / max(box.width, box.height))
        return draw(max(1, Int((turned ? box.height : box.width) * scale)), max(1, Int((turned ? box.width : box.height) * scale))) {
            $0.scaleBy(x: scale, y: scale)
            page.draw(with: .cropBox, to: $0)
        }
    }
    var pages: [[String: Any]] = []
    for number in line["pages"] as? [Int] ?? [] {
        autoreleasepool {
            var record: [String: Any] = ["page": number]
            let q = render(b, number), p = render(a, number), o = render(source, number)
            if let q {
                // A page that lost its picture is one flat colour where the source is not.
                record["colours"] = Set(stride(from: 0, to: q.data.count, by: 404).map { q.data[$0] >> 3 }).count
                if let p { record["ab"] = compare(p, q) }
                if let o { record["b"] = compare(q, o); record["sourceColours"] = Set(stride(from: 0, to: o.data.count, by: 404).map { o.data[$0] >> 3 }).count }
                if let p, let o { record["a"] = compare(p, o) }
            } else { record["error"] = "no page" }
            pages.append(record)
        }
    }
    return ["pages": pages, "count": b.pageCount, "sourceCount": source?.pageCount ?? 0]
}

/// Makes a small real file out of a large one: part of a photo, or one page of a scan.
func make(_ line: [String: Any]) -> [String: Any] {
    guard let from = line["a"] as? String, let to = line["out"] as? String else { return ["made": false] }
    let target = URL(fileURLWithPath: to)
    if to.hasSuffix(".pdf") {
        guard let document = PDFDocument(url: URL(fileURLWithPath: from)), let page = document.page(at: (line["page"] as? Int ?? 1) - 1) else { return ["made": false] }
        let one = PDFDocument()
        one.insert(page, at: 0)
        return ["made": one.write(to: target)]
    }
    let r = line["region"] as! [Double], width = line["width"] as! Int
    guard let source = open(from), let image = upright(source) else { return ["made": false] }
    let region = CGRect(x: r[0] * Double(image.width), y: r[1] * Double(image.height), width: r[2] * Double(image.width), height: r[3] * Double(image.height)).integral
    guard let p = pixels(image, region: region, width: width, height: max(1, Int(Double(width) * region.height / region.width))) else { return ["made": false] }
    var data = p.data
    let made = data.withUnsafeMutableBytes { buffer in
        CGContext(data: buffer.baseAddress, width: p.width, height: p.height, bitsPerComponent: 8, bytesPerRow: p.width * 4, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!.makeImage()!
    }
    let type = to.hasSuffix(".png") ? "public.png" : "public.jpeg"
    let destination = CGImageDestinationCreateWithURL(target as CFURL, type as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, made, [kCGImageDestinationLossyCompressionQuality: 0.93] as CFDictionary)
    return ["made": CGImageDestinationFinalize(destination)]
}

while let text = readLine() {
    autoreleasepool {
        guard let line = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else { print("{}"); return }
        let out: [String: Any]
        switch line["do"] as? String {
        case "pair": out = pair(line)
        case "pdf": out = pdf(line)
        case "make": out = make(line)
        default: out = info(line["a"] as? String ?? "")
        }
        print(String(data: try! JSONSerialization.data(withJSONObject: out), encoding: .utf8)!)
        fflush(stdout)
    }
}
