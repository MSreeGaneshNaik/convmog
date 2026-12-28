import AppKit
import AVFoundation
import PDFKit
import ImageIO
import CoreImage
import UniformTypeIdentifiers

struct ConvmogError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// A batch where some files worked: what was made, and what went wrong with the first one that didn't.
struct PartialFailure: LocalizedError {
    let made: [URL]
    let message: String
    var errorDescription: String? { message }
}

/// Every conversion runs locally: ImageIO, PDFKit, AVFoundation and the tools macOS ships
/// (afconvert, textutil, ditto, tar). ffmpeg is used only when it's installed.
enum Engine {
    static var ffmpeg: String? {
        ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg", "/opt/local/bin/ffmpeg"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    // MARK: - Naming: results land next to the original and never overwrite anything

    /// Names handed out but maybe not written yet. A batch runs four files at once, and photo.png and
    /// photo.jpg both becoming photo.heic must not pick the same name.
    private static var claimed = Set<String>()
    private static let claimLock = NSLock()

    static func unique(_ dir: URL, _ base: String, _ ext: String?) -> URL {
        func make(_ name: String) -> URL {
            let u = dir.appendingPathComponent(name)
            if let e = ext { return u.appendingPathExtension(e) }
            return u
        }
        claimLock.lock()
        defer { claimLock.unlock() }
        var url = make(base)
        var n = 2
        while FileManager.default.fileExists(atPath: url.path) || claimed.contains(url.path) {
            url = make("\(base) \(n)")
            n += 1
        }
        claimed.insert(url.path)
        return url
    }

    /// After a job the files are on disk (or cleaned up), so the disk alone decides names again.
    static func forgetClaims() {
        claimLock.lock()
        claimed.removeAll()
        claimLock.unlock()
    }

    static func output(_ src: URL, ext: String, suffix: String = "") -> URL {
        unique(src.deletingLastPathComponent(), src.deletingPathExtension().lastPathComponent + suffix, ext)
    }

    static func folder(_ src: URL, suffix: String) throws -> URL {
        var base = src.deletingPathExtension().lastPathComponent
        if base.lowercased().hasSuffix(".tar") { base = String(base.dropLast(4)) }
        let dir = unique(src.deletingLastPathComponent(), base + suffix, nil)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func pad(_ n: Int, _ total: Int) -> String {
        let s = String(n)
        return String(repeating: "0", count: max(0, String(total).count - s.count)) + s
    }

    /// Runs `body` to produce `out`; cleans up a half-written file if it fails.
    static func producing(_ out: URL, _ body: () throws -> Void) throws -> URL {
        do {
            try body()
            return out
        } catch {
            try? FileManager.default.removeItem(at: out)
            throw error
        }
    }

    @discardableResult
    static func run(_ exe: String, _ args: [String], cwd: URL? = nil) throws -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        if let cwd = cwd { p.currentDirectoryURL = cwd }
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        let pipe = Pipe()
        p.standardError = pipe
        try p.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard p.terminationStatus == 0 else {
            let tool = URL(fileURLWithPath: exe).lastPathComponent
            let last = text.split(separator: "\n").last.map(String.init) ?? ""
            throw ConvmogError(last.isEmpty ? "\(tool) stopped (code \(p.terminationStatus))" : "\(tool): \(last)")
        }
        return text
    }

    static func onMain<T>(_ body: () throws -> T) throws -> T {
        if Thread.isMainThread { return try body() }
        return try DispatchQueue.main.sync { try body() }
    }

    // MARK: - Images (ImageIO)

    static func pixelSize(_ url: URL) -> (Int, Int)? {
        if Catalog.ext(url) == "svg" {
            return svgSize(url).map { s -> (Int, Int) in
                let k = CGFloat(svgSide) / max(s.width, s.height)
                return (max(1, Int((s.width * k).rounded())), max(1, Int((s.height * k).rounded())))
            }
        }
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = p[kCGImagePropertyPixelWidth] as? Int,
              let h = p[kCGImagePropertyPixelHeight] as? Int else { return nil }
        return (w, h)
    }

    /// Decodes upright (EXIF orientation applied), optionally downscaled with high quality.
    static func loadImage(_ url: URL, maxPixel: Int? = nil) throws -> CGImage {
        if Catalog.ext(url) == "svg" {
            guard let size = pixelSize(url) else { throw ConvmogError("Can't read \(url.lastPathComponent)") }
            let k = min(1, CGFloat(maxPixel ?? svgSide) / CGFloat(max(size.0, size.1)))
            let w = max(1, Int((CGFloat(size.0) * k).rounded())), h = max(1, Int((CGFloat(size.1) * k).rounded()))
            let ctx = try canvas(w, h)
            ctx.clear(CGRect(x: 0, y: 0, width: w, height: h))
            try drawVector(url, in: ctx, fitting: CGRect(x: 0, y: 0, width: w, height: h))
            guard let image = ctx.makeImage() else { throw ConvmogError("Can't draw \(url.lastPathComponent)") }
            return image
        }
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            throw ConvmogError("Can't read \(url.lastPathComponent)")
        }
        var opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        if let m = maxPixel ?? pixelSize(url).map({ max($0.0, $0.1) }) {
            opts[kCGImageSourceThumbnailMaxPixelSize] = m
        }
        guard let image = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else {
            throw ConvmogError("Can't decode \(url.lastPathComponent)")
        }
        return image
    }

    /// Original metadata with orientation reset, since pixels are already upright.
    static func metadata(_ url: URL) -> [CFString: Any] {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              var p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] else { return [:] }
        p[kCGImagePropertyOrientation] = 1
        if var tiff = p[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
            tiff[kCGImagePropertyTIFFOrientation] = 1
            p[kCGImagePropertyTIFFDictionary] = tiff
        }
        p.removeValue(forKey: kCGImagePropertyPixelWidth)
        p.removeValue(forKey: kCGImagePropertyPixelHeight)
        return p
    }

    static func writeImage(_ image: CGImage, to out: URL, uti: String, quality: Double? = nil, props: [CFString: Any] = [:]) throws {
        guard let dest = CGImageDestinationCreateWithURL(out as CFURL, uti as CFString, 1, nil) else {
            throw ConvmogError("This Mac can't write .\(out.pathExtension)")
        }
        var p = props
        if let q = quality { p[kCGImageDestinationLossyCompressionQuality] = q }
        CGImageDestinationAddImage(dest, image, p as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            try? FileManager.default.removeItem(at: out)
            throw ConvmogError("Couldn't encode .\(out.pathExtension)")
        }
    }

    /// A drawing surface. It has an alpha channel only when the picture it's for does, unless `opaque` forces none.
    static func canvas(_ w: Int, _ h: Int, like image: CGImage? = nil, opaque: Bool = false) throws -> CGContext {
        let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
        let preferred = image?.colorSpace?.model == .rgb ? (image?.colorSpace ?? srgb) : srgb
        let alpha = !opaque && (image.map(hasAlpha) ?? true)
        let info = (alpha ? CGImageAlphaInfo.premultipliedLast : .noneSkipLast).rawValue
        let ctx = CGContext(data: nil, width: max(w, 1), height: max(h, 1), bitsPerComponent: 8, bytesPerRow: 0, space: preferred, bitmapInfo: info)
            ?? CGContext(data: nil, width: max(w, 1), height: max(h, 1), bitsPerComponent: 8, bytesPerRow: 0, space: srgb, bitmapInfo: info)
        guard let c = ctx else { throw ConvmogError("Not enough memory for that image") }
        c.interpolationQuality = .high
        return c
    }

    static func hasAlpha(_ image: CGImage) -> Bool {
        switch image.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast: return false
        default: return true
        }
    }

    /// Whether any pixel is actually see-through. The alpha channel alone says nothing: every macOS
    /// screenshot has one, with every pixel solid. Looked at on a copy at most 256px wide.
    static func isTransparent(_ image: CGImage) -> Bool {
        guard hasAlpha(image) else { return false }
        let k = min(1, 256 / CGFloat(max(image.width, image.height)))
        let w = max(1, Int(CGFloat(image.width) * k)), h = max(1, Int(CGFloat(image.height) * k))
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let data = ctx.data else { return true }
        let r = CGRect(x: 0, y: 0, width: w, height: h)
        ctx.clear(r)
        ctx.draw(image, in: r)
        let px = data.bindMemory(to: UInt8.self, capacity: w * h * 4)
        for i in stride(from: 3, to: w * h * 4, by: 4) where px[i] < 250 { return true }
        return false
    }

    /// Whether the file itself has transparency. JPEG and camera RAW never do; anything unknown counts as yes,
    /// so transparency is never thrown away. A canvas or a filter adds an alpha channel even to a RAW photo,
    /// so format choices look here, not at the processed pixels.
    static func sourceHasAlpha(_ url: URL) -> Bool {
        if let s = CGImageSourceCreateWithURL(url as CFURL, nil),
           let p = CGImageSourceCopyPropertiesAtIndex(s, 0, nil) as? [CFString: Any],
           let a = p[kCGImagePropertyHasAlpha] as? Bool { return a }
        guard let t = UTType(filenameExtension: Catalog.ext(url)) else { return true }
        return !(t.conforms(to: .jpeg) || t.conforms(to: .rawImage))
    }

    /// Image tools read one frame, so on an animated GIF they'd quietly return a still. Say so instead.
    static func refuseAnimated(_ src: URL) throws {
        guard Catalog.ext(src) == "gif", let s = CGImageSourceCreateWithURL(src as CFURL, nil),
              CGImageSourceGetCount(s) > 1 else { return }
        // Only ffmpeg's WEBP keeps the frames, and its wedge is there only when ffmpeg is installed.
        let webp = Engine.ffmpeg != nil && !Catalog.writableImages.contains("org.webmproject.webp")
        throw ConvmogError("Animated GIFs aren't supported by this tool" + (webp ? " — try WEBP, which keeps the animation" : ""))
    }

    static func flatten(_ image: CGImage) throws -> CGImage {
        let ctx = try canvas(image.width, image.height, like: image, opaque: true)
        let r = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        ctx.fill(r)
        ctx.draw(image, in: r)
        guard let out = ctx.makeImage() else { throw ConvmogError("Couldn't flatten the image") }
        return out
    }

    static func squared(_ image: CGImage) throws -> CGImage {
        let s = min(image.width, image.height)
        guard let crop = image.cropping(to: CGRect(x: (image.width - s) / 2, y: (image.height - s) / 2, width: s, height: s)) else {
            throw ConvmogError("Couldn't crop the image")
        }
        return crop
    }

    /// `size` scaled to fit inside `box`, centred, keeping its shape.
    static func fit(_ size: CGSize, in box: CGRect) -> CGRect {
        let k = min(box.width / size.width, box.height / size.height)
        let w = size.width * k, h = size.height * k
        return CGRect(x: box.midX - w / 2, y: box.midY - h / 2, width: w, height: h)
    }

    // MARK: Vector logos (SVG, or a one-page PDF): drawn fresh at every size, so even a 1024px icon is sharp.

    /// shortcut: the image tools see an SVG as a picture this many pixels on its long side; icons draw from the vector itself.
    static let svgSide = 2048

    static func svgSize(_ url: URL) -> CGSize? {
        guard let svg = NSImage(contentsOf: url), svg.size.width > 0, svg.size.height > 0 else { return nil }
        return svg.size
    }

    static func isVector(_ url: URL) -> Bool { ["svg", "pdf"].contains(Catalog.ext(url)) }

    /// Draws an SVG, or a PDF's first page as it's shown, to fit `box` in `ctx` (y up).
    static func drawVector(_ src: URL, in ctx: CGContext, fitting box: CGRect) throws {
        if Catalog.ext(src) == "pdf" {
            guard let page = try openPDF(src).page(at: 0) else { throw ConvmogError("That PDF has no pages") }
            let b = page.bounds(for: .cropBox), turned = abs(page.rotation) % 180 == 90
            let r = fit(turned ? CGSize(width: b.height, height: b.width) : b.size, in: box)
            ctx.saveGState()
            ctx.translateBy(x: r.minX, y: r.minY)
            ctx.scaleBy(x: r.width / (turned ? b.height : b.width), y: r.height / (turned ? b.width : b.height))
            page.draw(with: .cropBox, to: ctx)
            ctx.restoreGState()
            return
        }
        guard let svg = NSImage(contentsOf: src), svg.size.width > 0, svg.size.height > 0 else {
            throw ConvmogError("Can't read \(src.lastPathComponent)")
        }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        svg.draw(in: fit(svg.size, in: box))
        NSGraphicsContext.restoreGraphicsState()
    }

    /// ICO and ICNS with every size Windows and macOS ask for. Each is drawn from the source, fitted on a
    /// transparent square, so a wide logo keeps its ends instead of being cut to its middle.
    static func makeIcon(_ src: URL, ext: String) throws -> URL {
        let sides = ext == "ico" ? [16, 24, 32, 48, 64, 128, 256] : [16, 32, 64, 128, 256, 512, 1024]
        let picture: CGImage? = try isVector(src) ? nil : loadImage(src)
        var pngs: [(side: Int, png: Data)] = []
        for side in sides {
            let box = CGRect(x: 0, y: 0, width: side, height: side)
            let ctx = try canvas(side, side)
            ctx.clear(box)
            if let p = picture {
                ctx.draw(p, in: fit(CGSize(width: p.width, height: p.height), in: box))
            } else {
                try drawVector(src, in: ctx, fitting: box)
            }
            let data = NSMutableData()
            guard let image = ctx.makeImage(),
                  let dest = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil) else {
                throw ConvmogError("Couldn't draw the \(side)px icon")
            }
            CGImageDestinationAddImage(dest, image, nil)
            guard CGImageDestinationFinalize(dest) else { throw ConvmogError("Couldn't encode the \(side)px icon") }
            pngs.append((side, data as Data))
        }
        let out = output(src, ext: ext)
        return try producing(out) { try iconFile(pngs, ext: ext).write(to: out) }
    }

    /// An ICO or ICNS file: a short header and a list of PNGs. Written by hand because ImageIO puts only one size in an ICO.
    static func iconFile(_ pngs: [(side: Int, png: Data)], ext: String) -> Data {
        var d = Data()
        func le16(_ v: Int) { d.append(contentsOf: [UInt8(v & 0xFF), UInt8(v >> 8 & 0xFF)]) }
        func le32(_ v: Int) { le16(v & 0xFFFF); le16(v >> 16) }
        func be32(_ v: Int) { d.append(contentsOf: [24, 16, 8, 0].map { UInt8(v >> $0 & 0xFF) }) }
        if ext == "ico" {
            le16(0); le16(1); le16(pngs.count)
            var offset = 6 + 16 * pngs.count
            for p in pngs {
                d.append(contentsOf: [UInt8(p.side & 0xFF), UInt8(p.side & 0xFF), 0, 0])   // 256 is written as 0
                le16(1); le16(32); le32(p.png.count); le32(offset)
                offset += p.png.count
            }
            pngs.forEach { d.append($0.png) }
        } else {
            let types = [16: "icp4", 32: "icp5", 64: "icp6", 128: "ic07", 256: "ic08", 512: "ic09", 1024: "ic10"]
            d.append(contentsOf: Array("icns".utf8))
            be32(8 + pngs.reduce(0) { $0 + 8 + $1.png.count })
            for p in pngs {
                d.append(contentsOf: Array((types[p.side] ?? "ic10").utf8))
                be32(8 + p.png.count)
                d.append(p.png)
            }
        }
        return d
    }

    /// Saves in the source's own format when this Mac can write it, otherwise PNG (alpha) or JPG.
    static func saveSame(_ image: CGImage, like src: URL, suffix: String, quality: Double = 0.9, keepMeta: Bool = true) throws -> URL {
        try refuseAnimated(src)
        let e = Catalog.ext(src)
        let alpha = sourceHasAlpha(src) && isTransparent(image)
        var uti = "public.jpeg", ext = "jpg"
        if let t = UTType(filenameExtension: e), Catalog.writableImages.contains(t.identifier), !["ico", "icns", "gif"].contains(e) {
            uti = t.identifier
            ext = e
        } else if alpha {
            uti = "public.png"
            ext = "png"
        }
        let pixels = try (uti == "public.jpeg" && alpha ? flatten(image) : image)
        let out = output(src, ext: ext, suffix: suffix)
        return try producing(out) {
            try writeImage(pixels, to: out, uti: uti, quality: quality, props: keepMeta ? metadata(src) : [:])
        }
    }

    static func convertImage(_ src: URL, uti: String, ext: String) throws -> URL {
        if ext == "ico" || ext == "icns" { return try makeIcon(src, ext: ext) }
        var image = try loadImage(src)
        if ext == "jpg" || ext == "bmp", hasAlpha(image) { image = try flatten(image) }
        let lossy = ["jpg", "heic", "webp"].contains(ext)
        let keepMeta = !["gif", "bmp"].contains(ext)
        let final = image
        let out = output(src, ext: ext)
        return try producing(out) {
            try writeImage(final, to: out, uti: uti, quality: lossy ? 0.9 : nil, props: keepMeta ? metadata(src) : [:])
        }
    }

    static func compressImage(_ src: URL) throws -> URL {
        try refuseAnimated(src)
        let image = try loadImage(src)
        let alpha = sourceHasAlpha(src) && isTransparent(image)
        // Transparent art keeps its alpha in HEIC; everything else, screenshots included, becomes a lean JPG (or stays HEIC).
        if alpha, Catalog.writableImages.contains("public.heic") {
            let out = output(src, ext: "heic", suffix: "-small")
            return try producing(out) { try writeImage(image, to: out, uti: "public.heic", quality: 0.6, props: metadata(src)) }
        }
        let isHEIC = Catalog.canon(Catalog.ext(src)) == "heic"
        let pixels = try (alpha ? flatten(image) : image)
        let out = output(src, ext: isHEIC ? "heic" : "jpg", suffix: "-small")
        return try producing(out) {
            try writeImage(pixels, to: out, uti: isHEIC ? "public.heic" : "public.jpeg", quality: isHEIC ? 0.55 : 0.7, props: metadata(src))
        }
    }

    static func resizeImage(_ src: URL, factor: Double) throws -> URL {
        guard let size = pixelSize(src) else { throw ConvmogError("Can't read \(src.lastPathComponent)") }
        let side = max(1, Int(Double(max(size.0, size.1)) * factor))
        return try saveSame(loadImage(src, maxPixel: side), like: src, suffix: "-half")
    }

    /// Fits inside long × short (1920 × 1080 for 1080p), whichever way the photo is turned; never enlarges.
    static func resizeImage(_ src: URL, fitting long: Int, _ short: Int) throws -> URL {
        guard let size = pixelSize(src) else { throw ConvmogError("Can't read \(src.lastPathComponent)") }
        let longest = Double(max(size.0, size.1)), shortest = Double(min(size.0, size.1))
        let k = min(1, Double(long) / longest, Double(short) / shortest)
        return try saveSame(loadImage(src, maxPixel: max(1, Int((longest * k).rounded()))), like: src, suffix: "-1080p")
    }

    static func squareImage(_ src: URL) throws -> URL {
        try saveSame(squared(loadImage(src)), like: src, suffix: "-square")
    }

    static func rotateImage(_ src: URL) throws -> URL {
        let image = try loadImage(src)
        let w = image.width, h = image.height
        let ctx = try canvas(h, w, like: image)
        ctx.translateBy(x: 0, y: CGFloat(w))
        ctx.rotate(by: -.pi / 2)
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let out = ctx.makeImage() else { throw ConvmogError("Couldn't rotate the image") }
        return try saveSame(out, like: src, suffix: "-rotated")
    }

    static func flipImage(_ src: URL) throws -> URL {
        let image = try loadImage(src)
        let ctx = try canvas(image.width, image.height, like: image)
        ctx.translateBy(x: CGFloat(image.width), y: 0)
        ctx.scaleBy(x: -1, y: 1)
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard let out = ctx.makeImage() else { throw ConvmogError("Couldn't flip the image") }
        return try saveSame(out, like: src, suffix: "-flipped")
    }

    /// Everything that differs from the corner colour, in top-down pixel coordinates; nil when the image is one flat colour.
    /// Big images are scanned at up to 2000px and the box is rounded outwards, so no content is shaved.
    static func contentRect(_ image: CGImage) throws -> CGRect? {
        let k = min(1, 2000 / CGFloat(max(image.width, image.height)))
        let w = max(1, Int(CGFloat(image.width) * k)), h = max(1, Int(CGFloat(image.height) * k))
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let data = ctx.data else { throw ConvmogError("Not enough memory for that image") }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        let px = data.bindMemory(to: UInt8.self, capacity: w * h * 4)
        let br = Int(px[0]), bg = Int(px[1]), bb = Int(px[2]), ba = Int(px[3])
        let clearEdges = ba < 16
        let tolerance = 24
        var minX = w, minY = h, maxX = -1, maxY = -1
        for y in 0..<h {
            for x in 0..<w {
                let i = (y * w + x) * 4
                let a = Int(px[i + 3])
                var differs: Bool
                if clearEdges {
                    differs = a >= 16
                } else {
                    differs = abs(Int(px[i]) - br) > tolerance
                    differs = differs || abs(Int(px[i + 1]) - bg) > tolerance
                    differs = differs || abs(Int(px[i + 2]) - bb) > tolerance
                    differs = differs || abs(a - ba) > tolerance
                }
                if differs {
                    minX = min(minX, x); maxX = max(maxX, x)
                    minY = min(minY, y); maxY = max(maxY, y)
                }
            }
        }
        guard maxX >= 0 else { return nil }
        let pad = k < 1 ? 1 : 0
        let x0 = max(0, Int((CGFloat(minX) / k).rounded(.down)) - pad)
        let y0 = max(0, Int((CGFloat(minY) / k).rounded(.down)) - pad)
        let x1 = min(image.width, Int((CGFloat(maxX + 1) / k).rounded(.up)) + pad)
        let y1 = min(image.height, Int((CGFloat(maxY + 1) / k).rounded(.up)) + pad)
        return CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
    }

    // MARK: Crop. The person picks the area in CropPanel. Areas are 0…1 of the picture, top-left origin,
    // so the same area means the same thing on a preview, a full-size photo, or any page.

    /// What the crop window shows: a preview, the area to start from (the empty edges already trimmed),
    /// and the full size with its unit for the size readout.
    static func cropPreview(_ src: URL) throws -> (image: CGImage, start: CGRect, size: CGSize, unit: String) {
        let image: CGImage, size: CGSize, unit: String
        switch Catalog.kind(src) {
        case .pdf, .doc:
            let doc = try cropSource(src)
            guard let page = doc.page(at: 0) else { throw ConvmogError("That PDF has no pages") }
            let box = page.bounds(for: .cropBox), turned = abs(page.rotation) % 180 == 90
            image = try render(page, scale: min(3, 1400 / max(box.width, box.height)))
            size = turned ? CGSize(width: box.height, height: box.width) : box.size
            unit = "pt"
        default:
            try refuseAnimated(src)
            image = try loadImage(src, maxPixel: 1600)
            // The stored size comes before the "turned" tag (a portrait iPhone photo is stored landscape),
            // so it's matched to the upright preview.
            let stored = pixelSize(src) ?? (image.width, image.height)
            let full = (stored.0 >= stored.1) == (image.width >= image.height) ? stored : (stored.1, stored.0)
            size = CGSize(width: full.0, height: full.1)
            unit = "px"
        }
        let w = CGFloat(image.width), h = CGFloat(image.height)
        let start = try contentRect(image).map { CGRect(x: $0.minX / w, y: $0.minY / h, width: $0.width / w, height: $0.height / h) }
            ?? CGRect(x: 0, y: 0, width: 1, height: 1)
        return (image, start, size, unit)
    }

    static func crop(_ src: URL, to area: CGRect) throws -> URL {
        switch Catalog.kind(src) {
        case .pdf, .doc:
            let doc = try cropSource(src)
            cropPages(doc, to: area)
            return try writePDF(doc, to: output(src, ext: "pdf", suffix: "-cropped"))
        default:
            let image = try loadImage(src)
            guard let cropped = image.cropping(to: pixels(area, in: image)) else { throw ConvmogError("Couldn't crop the image") }
            return try saveSame(cropped, like: src, suffix: "-cropped")
        }
    }

    /// A PDF to crop: the file itself, or a document laid out on A4 pages.
    private static func cropSource(_ src: URL) throws -> PDFDocument {
        if Catalog.kind(src) == .pdf { return try openPDF(src) }
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("convmog-\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: temp) }
        try printPDF(loadDoc(src), to: temp)
        guard let data = try? Data(contentsOf: temp), let doc = PDFDocument(data: data) else {
            throw ConvmogError("Couldn't lay out \(src.lastPathComponent)")
        }
        return doc
    }

    /// An area (0…1, top-left origin) as whole pixels of `image`, at least 1×1 and inside it.
    static func pixels(_ area: CGRect, in image: CGImage) -> CGRect {
        let w = CGFloat(image.width), h = CGFloat(image.height)
        let x0 = min(max((area.minX * w).rounded(), 0), w - 1), y0 = min(max((area.minY * h).rounded(), 0), h - 1)
        let x1 = max(min((area.maxX * w).rounded(), w), x0 + 1), y1 = max(min((area.maxY * h).rounded(), h), y0 + 1)
        return CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
    }

    /// The same area on every page, measured on the page as it is shown (its crop box and rotation).
    static func cropPages(_ doc: PDFDocument, to area: CGRect) {
        for i in 0..<doc.pageCount {
            guard let page = doc.page(at: i) else { continue }
            let a = unrotate(area, by: page.rotation)
            let shown = page.bounds(for: .cropBox)
            // y runs down in the area and up in PDF points.
            let box = CGRect(x: shown.minX + a.minX * shown.width, y: shown.minY + (1 - a.maxY) * shown.height,
                             width: a.width * shown.width, height: a.height * shown.height)
            page.setBounds(box.intersection(shown), for: .cropBox)
        }
    }

    /// An area on a page shown turned clockwise by `degrees`, as the same area on the unturned page.
    static func unrotate(_ a: CGRect, by degrees: Int) -> CGRect {
        switch ((degrees % 360) + 360) % 360 {
        case 90: return CGRect(x: a.minY, y: 1 - a.maxX, width: a.height, height: a.width)
        case 180: return CGRect(x: 1 - a.maxX, y: 1 - a.maxY, width: a.width, height: a.height)
        case 270: return CGRect(x: 1 - a.maxY, y: a.minX, width: a.height, height: a.width)
        default: return a
        }
    }

    /// One Core Image context for every photo: making one is slow, and it's safe to share between threads.
    static let ciContext = CIContext()

    static func monoImage(_ src: URL) throws -> URL {
        let image = try loadImage(src)
        let input = CIImage(cgImage: image)
        guard let filter = CIFilter(name: "CIPhotoEffectMono") else { throw ConvmogError("Mono filter unavailable") }
        filter.setValue(input, forKey: kCIInputImageKey)
        guard let result = filter.outputImage,
              let out = ciContext.createCGImage(result, from: input.extent) else {
            throw ConvmogError("Couldn't process the image")
        }
        return try saveSame(out, like: src, suffix: "-mono")
    }

    static func stripImage(_ src: URL) throws -> URL {
        try saveSame(loadImage(src), like: src, suffix: "-clean", quality: 0.95, keepMeta: false)
    }

    // MARK: - PDF (PDFKit)

    static func openPDF(_ url: URL) throws -> PDFDocument {
        guard let doc = PDFDocument(url: url) else { throw ConvmogError("Can't open \(url.lastPathComponent)") }
        if doc.isLocked { throw ConvmogError("That PDF is password-protected") }
        return doc
    }

    static func writePDF(_ doc: PDFDocument, to out: URL, options: [PDFDocumentWriteOption: Any] = [:]) throws -> URL {
        let ok = options.isEmpty ? doc.write(to: out) : doc.write(to: out, withOptions: options)
        guard ok else {
            try? FileManager.default.removeItem(at: out)
            throw ConvmogError("Couldn't write the PDF")
        }
        return out
    }

    /// The page as a viewer shows it: its crop box, turned by its rotation.
    static func render(_ page: PDFPage, scale: CGFloat = 2) throws -> CGImage {
        let box = page.bounds(for: .cropBox)
        let turned = abs(page.rotation) % 180 == 90
        let w = Int(((turned ? box.height : box.width) * scale).rounded())
        let h = Int(((turned ? box.width : box.height) * scale).rounded())
        let ctx = try canvas(w, h)
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.scaleBy(x: scale, y: scale)
        page.draw(with: .cropBox, to: ctx)
        guard let image = ctx.makeImage() else { throw ConvmogError("Couldn't render the page") }
        return image
    }

    /// Images and/or PDFs → one PDF, in the order they were dragged.
    static func mergeToPDF(_ urls: [URL]) throws -> URL {
        let doc = PDFDocument()
        for u in urls {
            if Catalog.ext(u) == "pdf" {
                let source = try openPDF(u)
                for i in 0..<source.pageCount {
                    if let page = source.page(at: i)?.copy() as? PDFPage { doc.insert(page, at: doc.pageCount) }
                }
            } else {
                // Each page holds its bitmap until the PDF is written, so decode only what an A4 page at 300 dpi
                // can show (3508px on the long side). 30 photos at 48 MP would otherwise sit in memory at ~5.8 GB.
                try autoreleasepool {
                    let longest = pixelSize(u).map { max($0.0, $0.1) } ?? 3508
                    let image = try loadImage(u, maxPixel: min(longest, 3508))
                    let w = CGFloat(image.width), h = CGFloat(image.height)
                    let k = min(1, 842 / max(w, h))   // longest side fits an A4 page in points
                    guard let page = PDFPage(image: NSImage(cgImage: image, size: NSSize(width: w * k, height: h * k))) else {
                        throw ConvmogError("Couldn't place \(u.lastPathComponent)")
                    }
                    doc.insert(page, at: doc.pageCount)
                }
            }
        }
        guard doc.pageCount > 0 else { throw ConvmogError("Nothing to put in the PDF") }
        let out = output(urls[0], ext: "pdf", suffix: urls.count > 1 ? " merged" : "")
        return try writePDF(doc, to: out)
    }

    static func pdfToImages(_ src: URL, uti: String, ext: String) throws -> URL {
        let doc = try openPDF(src)
        guard doc.pageCount > 0 else { throw ConvmogError("That PDF has no pages") }
        if doc.pageCount == 1, let page = doc.page(at: 0) {
            let image = try render(page)
            let out = output(src, ext: ext)
            return try producing(out) { try writeImage(image, to: out, uti: uti, quality: 0.9) }
        }
        let dir = try folder(src, suffix: " pages")
        let base = src.deletingPathExtension().lastPathComponent
        // A failure part-way removes the whole folder, so no half-finished set of pages is left behind.
        return try producing(dir) {
            for i in 0..<doc.pageCount {
                guard let page = doc.page(at: i) else { continue }
                let file = dir.appendingPathComponent("\(base) \(pad(i + 1, doc.pageCount))").appendingPathExtension(ext)
                try autoreleasepool { try writeImage(render(page), to: file, uti: uti, quality: 0.9) }
            }
        }
    }

    static func pdfToText(_ src: URL) throws -> URL {
        let text = try openPDF(src).string ?? ""
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ConvmogError("No text in this PDF — run OCR first (⇧⌥ drag)")
        }
        let out = output(src, ext: "txt")
        return try producing(out) { try text.write(to: out, atomically: true, encoding: .utf8) }
    }

    static func pdfToDoc(_ src: URL, ext: String) throws -> URL {
        let doc = try openPDF(src)
        let all = NSMutableAttributedString()
        for i in 0..<doc.pageCount {
            if let s = doc.page(at: i)?.attributedString {
                all.append(s)
                all.append(NSAttributedString(string: "\n\n"))
            }
        }
        guard all.length > 0 else { throw ConvmogError("No text in this PDF — run OCR first (⇧⌥ drag)") }
        let out = output(src, ext: ext)
        return try producing(out) { try writeAttributed(all, to: out, ext: ext) }
    }

    static func compressPDF(_ src: URL) throws -> URL {
        let doc = try openPDF(src)
        guard #available(macOS 13.4, *) else { throw ConvmogError("PDF compression needs macOS 13.4 or later") }
        return try writePDF(doc, to: output(src, ext: "pdf", suffix: "-small"),
                            options: [.saveImagesAsJPEGOption: true, .optimizeImagesForScreenOption: true])
    }

    static func ocrPDF(_ src: URL) throws -> URL {
        let doc = try openPDF(src)
        return try writePDF(doc, to: output(src, ext: "pdf", suffix: "-ocr"), options: [.saveTextFromOCROption: true])
    }

    static func splitPDF(_ src: URL) throws -> URL {
        let doc = try openPDF(src)
        guard doc.pageCount > 1 else { throw ConvmogError("Only one page — nothing to split") }
        let dir = try folder(src, suffix: " pages")
        let base = src.deletingPathExtension().lastPathComponent
        return try producing(dir) {
            for i in 0..<doc.pageCount {
                guard let page = doc.page(at: i)?.copy() as? PDFPage else { continue }
                try autoreleasepool {
                    let single = PDFDocument()
                    single.insert(page, at: 0)
                    _ = try writePDF(single, to: dir.appendingPathComponent("\(base) \(pad(i + 1, doc.pageCount))").appendingPathExtension("pdf"))
                }
            }
        }
    }

    static func rotatePDF(_ src: URL) throws -> URL {
        let doc = try openPDF(src)
        for i in 0..<doc.pageCount {
            if let page = doc.page(at: i) { page.rotation = (page.rotation + 90) % 360 }
        }
        return try writePDF(doc, to: output(src, ext: "pdf", suffix: "-rotated"))
    }

    static func stripPDF(_ src: URL) throws -> URL {
        let doc = try openPDF(src)
        doc.documentAttributes = [:]
        return try writePDF(doc, to: output(src, ext: "pdf", suffix: "-clean"))
    }

    static func pdfCover(_ src: URL) throws -> URL {
        guard let page = try openPDF(src).page(at: 0) else { throw ConvmogError("That PDF has no pages") }
        let image = try render(page)
        let out = output(src, ext: "png", suffix: "-cover")
        return try producing(out) { try writeImage(image, to: out, uti: "public.png") }
    }

    // MARK: - Video & audio (AVFoundation)

    static func seconds(_ asset: AVAsset) -> Double {
        let s = CMTimeGetSeconds(asset.duration)
        return s.isFinite ? s : 0
    }

    static func export(_ asset: AVAsset, preset: String, to out: URL, type: AVFileType,
                       clean: Bool = false, range: CMTimeRange? = nil) throws {
        guard let session = AVAssetExportSession(asset: asset, presetName: preset) else {
            throw ConvmogError("This Mac can't run that export")
        }
        guard session.supportedFileTypes.contains(type) else {
            if preset == AVAssetExportPresetPassthrough {
                return try export(asset, preset: AVAssetExportPresetHighestQuality, to: out, type: type, clean: clean, range: range)
            }
            throw ConvmogError("Can't make .\(out.pathExtension) from this file")
        }
        session.outputURL = out
        session.outputFileType = type
        session.shouldOptimizeForNetworkUse = true
        if let r = range { session.timeRange = r }
        if clean {
            session.metadata = []
            session.metadataItemFilter = .forSharing()
        }
        let done = DispatchSemaphore(value: 0)
        session.exportAsynchronously { done.signal() }
        done.wait()
        guard session.status == .completed else {
            try? FileManager.default.removeItem(at: out)
            // Some streams can't be copied as they are into the new container (ProRes into MP4): re-encode them.
            if preset == AVAssetExportPresetPassthrough {
                return try export(asset, preset: AVAssetExportPresetHighestQuality, to: out, type: type, clean: clean, range: range)
            }
            throw ConvmogError(session.error?.localizedDescription ?? "Export failed")
        }
    }

    static func exportVideo(_ src: URL, preset: String, type: AVFileType, ext: String, suffix: String = "") throws -> URL {
        let out = output(src, ext: ext, suffix: suffix)
        try export(AVURLAsset(url: src), preset: preset, to: out, type: type)
        return out
    }

    static func container(_ src: URL) -> (AVFileType, String) {
        switch Catalog.ext(src) {
        case "mov": return (.mov, "mov")
        case "m4v": return (.m4v, "m4v")
        default: return (.mp4, "mp4")
        }
    }

    static func videoToGIF(_ src: URL) throws -> URL {
        let asset = AVURLAsset(url: src)
        let length = min(seconds(asset), 8)
        guard length > 0 else { throw ConvmogError("Couldn't read the video") }
        let fps = 12.0
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: 480, height: 480)
        let tolerance = CMTime(seconds: 0.5 / fps, preferredTimescale: 600)
        gen.requestedTimeToleranceBefore = tolerance
        gen.requestedTimeToleranceAfter = tolerance

        var frames: [CGImage] = []
        for i in 0..<max(1, Int(length * fps)) {
            let t = CMTime(seconds: Double(i) / fps, preferredTimescale: 600)
            if let frame = try? gen.copyCGImage(at: t, actualTime: nil) { frames.append(frame) }
        }
        guard !frames.isEmpty else { throw ConvmogError("Couldn't read any frames") }

        let out = output(src, ext: "gif")
        guard let dest = CGImageDestinationCreateWithURL(out as CFURL, "com.compuserve.gif" as CFString, frames.count, nil) else {
            throw ConvmogError("Couldn't create the GIF")
        }
        let loop: [CFString: Any] = [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]]
        let delay: [CFString: Any] = [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 1.0 / fps]]
        CGImageDestinationSetProperties(dest, loop as CFDictionary)
        for frame in frames { CGImageDestinationAddImage(dest, frame, delay as CFDictionary) }
        guard CGImageDestinationFinalize(dest) else {
            try? FileManager.default.removeItem(at: out)
            throw ConvmogError("Couldn't encode the GIF")
        }
        return out
    }

    static func videoToWAV(_ src: URL) throws -> URL {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension("m4a")
        defer { try? FileManager.default.removeItem(at: temp) }
        try export(AVURLAsset(url: src), preset: AVAssetExportPresetAppleM4A, to: temp, type: .m4a)
        let out = output(src, ext: "wav")
        return try producing(out) { try run("/usr/bin/afconvert", ["-f", "WAVE", "-d", "LEI16", temp.path, out.path]) }
    }

    static func muteVideo(_ src: URL) throws -> URL {
        let asset = AVURLAsset(url: src)
        let comp = AVMutableComposition()
        guard let video = asset.tracks(withMediaType: .video).first,
              let track = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw ConvmogError("No video track found")
        }
        try track.insertTimeRange(CMTimeRange(start: .zero, duration: asset.duration), of: video, at: .zero)
        track.preferredTransform = video.preferredTransform
        let (type, ext) = container(src)
        let out = output(src, ext: ext, suffix: "-muted")
        try export(comp, preset: AVAssetExportPresetPassthrough, to: out, type: type)
        return out
    }

    static func stripVideo(_ src: URL) throws -> URL {
        let (type, ext) = container(src)
        let out = output(src, ext: ext, suffix: "-clean")
        try export(AVURLAsset(url: src), preset: AVAssetExportPresetPassthrough, to: out, type: type, clean: true)
        return out
    }

    static func videoFrame(_ src: URL) throws -> URL {
        let asset = AVURLAsset(url: src)
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        let at = CMTime(seconds: min(1, seconds(asset) / 2), preferredTimescale: 600)
        let image = try gen.copyCGImage(at: at, actualTime: nil)
        let out = output(src, ext: "jpg", suffix: "-frame")
        return try producing(out) { try writeImage(image, to: out, uti: "public.jpeg", quality: 0.92) }
    }

    static func joinMedia(_ urls: [URL], video: Bool) throws -> URL {
        let comp = AVMutableComposition()
        let videoTrack = video ? comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) : nil
        let audioTrack = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
        var cursor = CMTime.zero
        var shape: (size: CGSize, turn: CGAffineTransform)?
        for u in urls {
            let asset = AVURLAsset(url: u)
            let span = CMTimeRange(start: .zero, duration: asset.duration)
            if let vt = videoTrack, let v = asset.tracks(withMediaType: .video).first {
                // One track has one size and one rotation, so a portrait clip joined to a landscape one would come out sideways.
                if let first = shape, first.size != v.naturalSize || first.turn != v.preferredTransform {
                    throw ConvmogError("Join needs clips with the same size and orientation — \(u.lastPathComponent) differs")
                }
                if shape == nil {
                    shape = (v.naturalSize, v.preferredTransform)
                    vt.preferredTransform = v.preferredTransform
                }
                try vt.insertTimeRange(span, of: v, at: cursor)
            }
            if let at = audioTrack, let a = asset.tracks(withMediaType: .audio).first {
                try at.insertTimeRange(span, of: a, at: cursor)
            }
            cursor = CMTimeAdd(cursor, asset.duration)
        }
        if let at = audioTrack, at.segments.isEmpty { comp.removeTrack(at) }
        let out = output(urls[0], ext: video ? "mp4" : "m4a", suffix: " joined")
        try export(comp, preset: video ? AVAssetExportPresetHighestQuality : AVAssetExportPresetAppleM4A,
                   to: out, type: video ? .mp4 : .m4a)
        return out
    }

    static func ringtone(_ src: URL) throws -> URL {
        let asset = AVURLAsset(url: src)
        let length = min(seconds(asset), 30)
        guard length > 0 else { throw ConvmogError("Couldn't read the audio") }
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension("m4a")
        defer { try? FileManager.default.removeItem(at: temp) }   // gone once moved; still there if anything failed
        try export(asset, preset: AVAssetExportPresetAppleM4A, to: temp, type: .m4a,
                   range: CMTimeRange(start: .zero, duration: CMTime(seconds: length, preferredTimescale: 600)))
        let out = output(src, ext: "m4r")
        try FileManager.default.moveItem(at: temp, to: out)
        return out
    }

    static func afconvert(_ src: URL, ext: String, suffix: String = "", args: [String]) throws -> URL {
        let out = output(src, ext: ext, suffix: suffix)
        return try producing(out) { try run("/usr/bin/afconvert", args + [src.path, out.path]) }
    }

    // MARK: - ffmpeg (optional)

    /// H.264 needs an even width and height, so odd sizes (a 1365×767 window recording) round down by a pixel.
    static let evenSize = ["-vf", "scale=trunc(iw/2)*2:trunc(ih/2)*2"]
    /// The one H.264 recipe every re-encode shares; the quality options follow it.
    static let x264 = evenSize + ["-c:v", "libx264", "-pix_fmt", "yuv420p"]

    static let ffArgs: [String: [String]] = [
        "mp4": x264 + ["-preset", "veryfast", "-crf", "23", "-c:a", "aac", "-b:a", "192k", "-movflags", "+faststart"],
        "mov": x264 + ["-preset", "veryfast", "-crf", "23", "-c:a", "aac", "-b:a", "192k"],
        "webm": ["-c:v", "libvpx-vp9", "-crf", "33", "-b:v", "0", "-row-mt", "1", "-c:a", "libopus", "-b:a", "128k"],
        // Every audio, video and subtitle stream, but not the data tracks iPhones and cameras add: MKV can't hold them.
        "mkv": ["-map", "0", "-map", "-0:d", "-c", "copy"],
        "avi": evenSize + ["-c:v", "mpeg4", "-q:v", "4", "-c:a", "libmp3lame", "-q:a", "3"],
        "gif": ["-t", "8", "-vf", "fps=12,scale=480:-1:flags=lanczos,split[a][b];[a]palettegen[p];[b][p]paletteuse", "-loop", "0"],
        "mp3": ["-vn", "-c:a", "libmp3lame", "-q:a", "2"],
        "m4a": ["-vn", "-c:a", "aac", "-b:a", "192k"],
        "wav": ["-vn", "-c:a", "pcm_s16le"],
        "flac": ["-vn", "-c:a", "flac"],
        "ogg": ["-vn", "-c:a", "libvorbis", "-q:a", "5"],
        "opus": ["-vn", "-c:a", "libopus", "-b:a", "128k"],
        "webp": ["-c:v", "libwebp", "-quality", "85"],
    ]

    static func ff(_ src: URL, ext: String, suffix: String = "", args: [String]? = nil) throws -> URL {
        guard let bin = ffmpeg else { throw ConvmogError("Needs ffmpeg — run: brew install ffmpeg") }
        let out = output(src, ext: ext, suffix: suffix)
        let codec = args ?? ffArgs[ext] ?? []
        return try producing(out) {
            try run(bin, ["-hide_banner", "-loglevel", "error", "-nostdin", "-y", "-i", src.path] + codec + [out.path])
        }
    }

    static func normalizeAudio(_ src: URL) throws -> URL {
        let e = Catalog.canon(Catalog.ext(src))
        let target = ffArgs[e] != nil ? e : "m4a"
        return try ff(src, ext: target, suffix: "-loud",
                      // loudnorm works at 192 kHz internally; without -ar the file comes out at that rate, 4× the size.
                      args: ["-af", "loudnorm=I=-16:TP=-1.5:LRA=11"] + (ffArgs[target] ?? []) + ["-ar", "48000"])
    }

    // MARK: - Documents (textutil + Cocoa text system)

    static func convertDoc(_ src: URL, to ext: String) throws -> URL {
        let out = output(src, ext: ext)
        if ext == "pdf" || Catalog.canon(Catalog.ext(src)) == "md" {
            let text = try loadDoc(src)
            return try producing(out) { try writeAttributed(text, to: out, ext: ext) }
        }
        // -noload: an HTML file's linked images and stylesheets are not fetched from the web.
        return try producing(out) { try run("/usr/bin/textutil", ["-noload", "-convert", ext, "-output", out.path, src.path]) }
    }

    static func mergeDocs(_ urls: [URL]) throws -> URL {
        let all = NSMutableAttributedString()
        for (i, u) in urls.enumerated() {
            if i > 0 { all.append(NSAttributedString(string: "\n\n")) }
            all.append(try loadDoc(u))
        }
        let out = output(urls[0], ext: "docx", suffix: " merged")
        return try producing(out) { try writeAttributed(all, to: out, ext: "docx") }
    }

    static func loadDoc(_ src: URL) throws -> NSAttributedString {
        switch Catalog.canon(Catalog.ext(src)) {
        case "md":
            let text = try String(contentsOf: src, encoding: .utf8)
            return try onMain { markdown(text) }
        case "html":
            // Apple's HTML reader fetches the images and stylesheets a page links to, and waits for them on the
            // main thread. textutil -noload reads the page in its own process without touching the network.
            let temp = FileManager.default.temporaryDirectory.appendingPathComponent("convmog-\(UUID().uuidString).rtf")
            defer { try? FileManager.default.removeItem(at: temp) }
            try run("/usr/bin/textutil", ["-noload", "-convert", "rtf", "-output", temp.path, src.path])
            return try onMain { try NSAttributedString(url: temp, options: [:], documentAttributes: nil) }
        default:
            return try onMain { try NSAttributedString(url: src, options: [:], documentAttributes: nil) }
        }
    }

    static func writeAttributed(_ text: NSAttributedString, to out: URL, ext: String) throws {
        if ext == "pdf" { return try printPDF(text, to: out) }
        let types: [String: NSAttributedString.DocumentType] = [
            "docx": .officeOpenXML, "rtf": .rtf, "html": .html, "odt": .openDocument, "doc": .docFormat, "txt": .plain,
        ]
        guard let type = types[ext] else { throw ConvmogError("Can't write .\(ext)") }
        var attrs: [NSAttributedString.DocumentAttributeKey: Any] = [.documentType: type]
        if type == .plain || type == .html { attrs[.characterEncoding] = String.Encoding.utf8.rawValue }
        let data = try onMain { try text.data(from: NSRange(location: 0, length: text.length), documentAttributes: attrs) }
        try data.write(to: out)
    }

    /// Paginates attributed text onto A4 pages and saves straight to a PDF file.
    static func printPDF(_ text: NSAttributedString, to out: URL) throws {
        let ok: Bool = try onMain {
            let info = NSPrintInfo()
            info.paperSize = NSSize(width: 595, height: 842)
            info.topMargin = 56
            info.bottomMargin = 56
            info.leftMargin = 56
            info.rightMargin = 56
            info.horizontalPagination = .fit
            info.verticalPagination = .automatic
            info.isHorizontallyCentered = false
            info.isVerticallyCentered = false
            info.jobDisposition = .save
            info.dictionary()[NSPrintInfo.AttributeKey.jobSavingURL.rawValue] = out

            let width = info.paperSize.width - info.leftMargin - info.rightMargin
            let view = NSTextView(frame: NSRect(x: 0, y: 0, width: width, height: 100))
            view.appearance = NSAppearance(named: .aqua)
            view.isVerticallyResizable = true
            view.textContainerInset = .zero
            view.textContainer?.widthTracksTextView = true
            view.textStorage?.setAttributedString(text)
            if let lm = view.layoutManager, let tc = view.textContainer {
                lm.ensureLayout(for: tc)
                view.setFrameSize(NSSize(width: width, height: max(lm.usedRect(for: tc).height + 4, 100)))
            }
            let op = NSPrintOperation(view: view, printInfo: info)
            op.showsPrintPanel = false
            op.showsProgressPanel = false
            return op.run()
        }
        guard ok else { throw ConvmogError("Couldn't lay out the PDF") }
    }

    /// Light Markdown → rich text: headings, bullets, code blocks, and inline bold/italic/code/links.
    static func markdown(_ source: String) -> NSAttributedString {
        let out = NSMutableAttributedString()
        let body = NSFont.systemFont(ofSize: 11.5)
        let mono = NSFont.monospacedSystemFont(ofSize: 10.5, weight: .regular)
        let ink = NSColor.black
        var inCode = false

        for raw in source.components(separatedBy: "\n") {
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") {
                inCode.toggle()
                continue
            }
            if inCode {
                out.append(NSAttributedString(string: raw + "\n", attributes: [.font: mono, .foregroundColor: ink]))
                continue
            }
            var line = raw
            var font = body
            var after: CGFloat = 4
            if line.hasPrefix("### ") {
                font = .systemFont(ofSize: 13.5, weight: .semibold); line.removeFirst(4); after = 6
            } else if line.hasPrefix("## ") {
                font = .systemFont(ofSize: 16, weight: .semibold); line.removeFirst(3); after = 8
            } else if line.hasPrefix("# ") {
                font = .systemFont(ofSize: 21, weight: .bold); line.removeFirst(2); after = 10
            } else if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") {
                line = "•  " + String(trimmed.dropFirst(2))
            }
            let para = NSMutableParagraphStyle()
            para.paragraphSpacing = after
            para.lineHeightMultiple = 1.15

            let parsed = (try? NSAttributedString(markdown: line, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
                ?? NSAttributedString(string: line)
            let m = NSMutableAttributedString(attributedString: parsed)
            let whole = NSRange(location: 0, length: m.length)
            m.addAttributes([.font: font, .foregroundColor: ink, .paragraphStyle: para], range: whole)
            m.enumerateAttribute(.inlinePresentationIntent, in: whole) { value, range, _ in
                guard let bits = (value as? NSNumber)?.uintValue else { return }
                let intent = InlinePresentationIntent(rawValue: bits)
                var f = font
                if intent.contains(.stronglyEmphasized) { f = NSFontManager.shared.convert(f, toHaveTrait: .boldFontMask) }
                if intent.contains(.emphasized) { f = NSFontManager.shared.convert(f, toHaveTrait: .italicFontMask) }
                if intent.contains(.code) { f = mono }
                m.addAttribute(.font, value: f, range: range)
            }
            m.append(NSAttributedString(string: "\n", attributes: [.font: font, .paragraphStyle: para]))
            out.append(m)
        }
        return out
    }

    // MARK: - Archives (ditto, zip, tar — all built in)

    static func zip(_ urls: [URL]) throws -> URL {
        if urls.count == 1 {
            let src = urls[0]
            let out = unique(src.deletingLastPathComponent(), src.lastPathComponent, "zip")
            return try producing(out) {
                try run("/usr/bin/ditto", ["-c", "-k", "--sequesterRsrc", "--keepParent", src.path, out.path])
            }
        }
        let dir = urls[0].deletingLastPathComponent()
        let together = urls.allSatisfy { $0.deletingLastPathComponent().standardizedFileURL == dir.standardizedFileURL }
        let out = unique(dir, "Archive", "zip")
        // "./" so a file named like an option (-m would delete the files after zipping them) stays a file name.
        let items = together ? urls.map { "./" + $0.lastPathComponent } : urls.map(\.path)
        let flags = ["-r", "-q", "-y"] + (together ? [] : ["-j"])   // -j: no Users/<name>/… paths inside
        return try producing(out) {
            try run("/usr/bin/zip", flags + [out.path] + items + ["-x", "*.DS_Store"], cwd: dir)
        }
    }

    static func extract(_ src: URL) throws -> URL {
        let dir = try folder(src, suffix: "")
        return try producing(dir) { try run("/usr/bin/tar", ["-xf", src.path, "-C", dir.path]) }
    }
}
