import AppKit
import ImageIO
import PDFKit
import AVFoundation

@MainActor
enum SelfTest {
    static func run() -> Bool {
        _ = NSApplication.shared
        var failures: [String] = []
        func check(_ ok: Bool, _ what: String) { if !ok { failures.append(what) } }

        for n in 1...12 {
            let sweep = 2 * Double.pi / Double(n)
            for i in 0..<n {
                let a = Double.pi / 2 - Double(i) * sweep
                let got = WheelView.wedge(dx: CGFloat(cos(a) * 100), dy: CGFloat(sin(a) * 100), count: n)
                check(got == i, "wedge \(i) of \(n) came back as \(got)")
            }
        }

        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("convmog-selftest-\(UUID().uuidString)")
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        fm.createFile(atPath: dir.appendingPathComponent("photo.heic").path, contents: Data())
        let src = dir.appendingPathComponent("photo.png")
        check(Engine.output(src, ext: "heic").lastPathComponent == "photo 2.heic", "a name clash must get \" 2\"")
        check(Engine.output(src, ext: "jpg").lastPathComponent == "photo.jpg", "a free name must be used as is")

        let at = { (name: String) in URL(fileURLWithPath: "/x/" + name) }
        check(Catalog.kind(at("a.tar.gz")) == .archive, "a.tar.gz is an archive")
        check(Catalog.kind(at("log.gz")) == .other, "a lone .gz is not an archive")
        check(Catalog.kind(at("app.tar.gz.sha256")) == .other, "the checksum of a .tar.gz is not an archive")
        check(Engine.unique(dir, "Twin", "png").path.lowercased() != Engine.unique(dir, "twin", "png").path.lowercased(),
              "names that differ only in case get separate files")
        check(Catalog.kind(at("clip.MP4")) == .video, "MP4 is a video")
        check(Catalog.kind(at("pic.jpeg")) == .image, "JPEG is an image")
        check(Catalog.allAre([at("pic.jpeg")], "jpg"), "jpeg counts as jpg")
        let png = Catalog.actions(for: [at("photo.png")], tools: false).map(\.label)
        check(png.contains("JPG") && png.contains("PDF"), "a PNG is offered JPG and PDF (got \(png))")
        check(!png.contains("PNG"), "a PNG is not offered PNG")

        let box = Mark.path(side: 256).bounds
        check(abs(box.width - 256) < 0.5 && abs(box.height - 256) < 0.5, "the mark fills its grid (got \(box))")

        let imageTools = Catalog.actions(for: [at("photo.png")], tools: true).map(\.label)
        check(imageTools.contains("Crop") && imageTools.contains("Flip"), "an image is offered Crop and Flip (got \(imageTools))")
        check(Catalog.actions(for: [at("scan.pdf")], tools: true).contains { $0.label == "Crop" }, "a PDF is offered Crop")
        check(Catalog.actions(for: [at("notes.docx")], tools: true).contains { $0.label == "Crop" }, "a Word doc is offered Crop")

        do {
            let red = CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1), blue = CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1)
            let pair = try makePNG(in: dir, "pair.png", 2, 1) { ctx in
                ctx.setFillColor(red); ctx.fill(CGRect(x: 0, y: 0, width: 1, height: 1))
                ctx.setFillColor(blue); ctx.fill(CGRect(x: 1, y: 0, width: 1, height: 1))
            }
            let flipped = try rgba(Engine.flipImage(pair))
            check(flipped.count == 8 && flipped[2] > 200 && flipped[0] < 60, "Flip puts the right-hand pixel on the left (got \(flipped))")

            let sheet = try makePNG(in: dir, "sheet.png", 40, 30) { ctx in
                ctx.setFillColor(CGColor(gray: 1, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: 40, height: 30))
                ctx.setFillColor(CGColor(gray: 0, alpha: 1)); ctx.fill(CGRect(x: 12, y: 30 - 8 - 6, width: 10, height: 6))
            }
            let start = try Engine.cropPreview(sheet).start
            let block = CGRect(x: 12.0 / 40, y: 8.0 / 30, width: 10.0 / 40, height: 6.0 / 30)
            let startsOnInk = abs(start.minX - block.minX) < 0.01 && abs(start.minY - block.minY) < 0.01
                && abs(start.width - block.width) < 0.01 && abs(start.height - block.height) < 0.01
            check(startsOnInk, "the crop window starts from the trimmed edges (got \(start), want \(block))")
            let cut = try Engine.crop(sheet, to: block)
            let size = Engine.pixelSize(cut)
            check(size?.0 == 10 && size?.1 == 6, "Crop cuts an image to the picked area (got \(String(describing: size)))")
            check(darkShare(try rgba(cut)) > 0.95, "Crop cuts at the picked place, not just the picked size")

            let rotated = try Engine.rotateImage(pair)
            let upright = try rgba(rotated)
            check(Engine.pixelSize(rotated).map { $0 == (1, 2) } == true && upright[0] > 200 && upright[2] < 60,
                  "Rotate turns clockwise (got \(upright))")

            let sideways = dir.appendingPathComponent("sideways.jpg")
            try Engine.writeImage(Engine.flatten(Engine.loadImage(pair)), to: sideways, uti: "public.jpeg", quality: 1,
                                  props: [kCGImagePropertyOrientation: 6])
            let straightened = try Engine.convertImage(sideways, uti: "public.png", ext: "png")
            let tag = CGImageSourceCreateWithURL(straightened as CFURL, nil)
                .flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) as? [CFString: Any] }?[kCGImagePropertyOrientation] as? Int ?? 1
            check(Engine.pixelSize(straightened).map { $0 == (1, 2) } == true && tag == 1,
                  "a photo tagged as turned comes out upright with the tag reset (got \(String(describing: Engine.pixelSize(straightened))), tag \(tag))")
            let shown = try Engine.cropPreview(sideways).size
            check(shown == CGSize(width: 1, height: 2), "the crop window measures a turned photo upright (got \(shown))")

            let solid = try Engine.loadImage(sheet)
            check(Engine.sourceHasAlpha(sheet) && !Engine.isTransparent(solid), "a solid picture with an alpha channel isn't transparent")
            let grain = try makePNG(in: dir, "grain.png", 200, 150) { ctx in
                guard let data = ctx.data else { return }
                let count = ctx.bytesPerRow * 150, px = data.bindMemory(to: UInt8.self, capacity: count)
                var seed: UInt32 = 7
                for i in 0..<count {
                    seed = seed &* 1664525 &+ 1013904223
                    px[i] = i % 4 == 3 ? 255 : UInt8(seed >> 24)
                }
            }
            check(try Engine.compressImage(grain).pathExtension == "jpg", "Compress turns a busy opaque PNG into a smaller JPG")
            let sha = String(repeating: "b", count: 40)
            let refs = "001e# service=git-upload-pack\n0000015b\(String(repeating: "a", count: 40)) HEAD\0symref=HEAD:refs/heads/main agent=git\n003f\(sha) refs/heads/main\n0000"
            check(AppDelegate.mainCommit(in: refs) == sha, "the update check finds main's commit in GitHub's reply")
            let info = Bundle.main.infoDictionary ?? [:]
            check(AppDelegate.version.range(of: "^[0-9]+\\.[0-9]+(\\.[0-9]+)?$", options: .regularExpression) != nil
                  && !(info["CFBundleVersion"] as? String ?? "").isEmpty && info["ConvmogBuilt"] is Date,
                  "the app carries a version number, a build and a build date (got \(AppDelegate.version))")
            if let script = AppDelegate.writeUpdateScript() {
                let body = (try? String(contentsOf: script, encoding: .utf8)) ?? ""
                check(fm.isExecutableFile(atPath: script.path) && body.hasPrefix("#!/bin/bash\n") && body.contains(AppDelegate.installLine),
                      "the update script Terminal runs is executable and runs the install line")
                try? fm.removeItem(at: script)
            } else {
                failures.append("the update script couldn't be written")
            }
            let clearLogo = try makePNG(in: dir, "clear-logo.png", 40, 10) { ctx in
                ctx.clear(CGRect(x: 0, y: 0, width: 40, height: 10))
                ctx.setFillColor(red); ctx.fill(CGRect(x: 0, y: 3, width: 40, height: 4))
            }
            check(Engine.isTransparent(try Engine.loadImage(clearLogo)), "a logo on a clear background is transparent")

            let banner = try makePNG(in: dir, "banner.png", 400, 100) { ctx in
                ctx.setFillColor(red); ctx.fill(CGRect(x: 0, y: 0, width: 400, height: 100))
            }
            let ico = try Engine.convertImage(banner, uti: "com.microsoft.ico", ext: "ico"), icoFits = try fitted(ico)
            check(frameCount(ico) == 7 && icoFits, "an ICO holds 7 sizes with the wide logo fitted (got \(frameCount(ico)) sizes, fitted \(icoFits))")
            let icns = try Engine.convertImage(banner, uti: "com.apple.icns", ext: "icns"), icnsFits = try fitted(icns)
            check(frameCount(icns) == 7 && icnsFits, "an ICNS holds 7 sizes with the wide logo fitted (got \(frameCount(icns)) sizes, fitted \(icnsFits))")
            let fromIco = (try? Engine.convertImage(ico, uti: "public.png", ext: "png")).flatMap(Engine.pixelSize)
            let fromIcns = (try? Engine.convertImage(icns, uti: "public.png", ext: "png")).flatMap(Engine.pixelSize)
            check(fromIco.map { $0 == (256, 256) } == true && fromIcns.map { $0 == (1024, 1024) } == true,
                  "icons open at their biggest size (got \(String(describing: fromIco)), \(String(describing: fromIcns)))")
            let vectorLogo = try Engine.mergeToPDF([banner])
            check(Catalog.actions(for: [vectorLogo], tools: false).contains { $0.label == "ICO" }, "a one-page PDF is offered ICO")
            let pdfIcon = try Engine.makeIcon(vectorLogo, ext: "ico"), pdfFits = try fitted(pdfIcon)
            check(frameCount(pdfIcon) == 7 && pdfFits, "a PDF logo becomes a fitted ICO with 7 sizes (got \(frameCount(pdfIcon)), fitted \(pdfFits))")
            if Catalog.svgReadable {
                let svg = dir.appendingPathComponent("mark.svg")
                try "<svg xmlns='http://www.w3.org/2000/svg' width='40' height='10'><rect width='40' height='10' fill='#f00'/></svg>"
                    .write(to: svg, atomically: true, encoding: .utf8)
                check(Catalog.kind(svg) == .image, "an SVG logo counts as a picture")
                let svgIcon = try Engine.makeIcon(svg, ext: "ico"), svgFits = try fitted(svgIcon)
                check(frameCount(svgIcon) == 7 && svgFits, "an SVG logo becomes a fitted ICO with 7 sizes (got \(frameCount(svgIcon)), fitted \(svgFits))")
                let percent = dir.appendingPathComponent("percent.svg")
                try "<svg xmlns='http://www.w3.org/2000/svg' width='100%' height='100%' viewBox='0 0 40 10'><rect width='40' height='10' fill='#f00'/></svg>"
                    .write(to: percent, atomically: true, encoding: .utf8)
                let shape = Engine.pixelSize(percent)
                let flat = (try? Engine.convertImage(percent, uti: "public.png", ext: "png")).flatMap { try? rgba($0) } ?? []
                let edge = (2 * 2048 + 1024) * 4
                check(shape.map { $0 == (2048, 512) } == true && flat.count == 2048 * 512 * 4 && flat[edge] > 200 && flat[edge + 3] == 255,
                      "an SVG sized in percent keeps its shape (got \(String(describing: shape)))")
            }

            let kinds = ["png": "public.png", "bmp": "com.microsoft.bmp", "tiff": "public.tiff", "gif": "com.compuserve.gif"]
            var twins: [URL] = []
            for (e, uti) in kinds {
                let u = dir.appendingPathComponent("dup.\(e)")
                try Engine.writeImage(Engine.loadImage(pair), to: u, uti: uti)
                twins.append(u)
            }
            let jpgs = try Catalog.each({ try Engine.convertImage($0, uti: "public.jpeg", ext: "jpg") })(twins)
            check(Set(jpgs.map(\.path)).count == 4 && jpgs.allSatisfy { fm.fileExists(atPath: $0.path) },
                  "a batch never gives two files the same name (got \(jpgs.map(\.lastPathComponent)))")

            if let toJPG = Catalog.actions(for: [pair, sideways], tools: false).first(where: { $0.label == "JPG" }), case .now(let job) = toJPG.work {
                check(try job([pair, sideways]).contains(sideways), "a JPG in a batch going to JPG is left as it is")
            } else {
                failures.append("a PNG and a JPG together are offered JPG")
            }

            let md = dir.appendingPathComponent("notes.md")
            try "# Shopping\n\n- **milk** and eggs\n".write(to: md, atomically: true, encoding: .utf8)
            check(try Engine.loadDoc(Engine.convertDoc(md, to: "docx")).string.contains("milk"), "Markdown becomes a Word file with its text")
            let word = try Engine.convertDoc(md, to: "docx")
            let offMain = NSMutableString()
            let done = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                offMain.setString((try? Engine.loadDoc(word))?.string ?? "")
                if (try? Engine.convertDoc(md, to: "rtf")) != nil { offMain.append(" written") }
                done.signal()
            }
            check(done.wait(timeout: .now() + 10) == .success && offMain.contains("milk") && offMain.contains(" written"),
                  "documents are read and written without waiting on the main thread (got \"\(offMain)\")")
            check(DragWatcher.isPromise([NSPasteboard.PasteboardType("com.apple.NSFilePromiseItemMetaData")]) && !DragWatcher.isPromise([.fileURL]),
                  "a drag that hands over its file only on drop is recognised")
            let printed = try Engine.openPDF(Engine.convertDoc(md, to: "pdf"))
            check(printed.pageCount >= 1 && (printed.string ?? "").contains("Shopping"), "Markdown becomes a PDF with its text")
            let accented = dir.appendingPathComponent("cafe.html")
            try "<p>café — “hi”</p>".write(to: accented, atomically: true, encoding: .utf8)
            let plain = (try? String(contentsOf: Engine.convertDoc(accented, to: "txt"), encoding: .utf8)) ?? ""
            let loaded = (try? Engine.loadDoc(accented))?.string ?? ""
            check(plain.contains("café — “hi”") && loaded.contains("café"),
                  "an HTML page without a charset is read as UTF-8 (got \"\(plain)\", \"\(loaded)\")")
            let archive = dir.appendingPathComponent("saved.webarchive")
            let page: [String: Any] = [
                "WebResourceData": Data("<html><body><p>Saved page</p></body></html>".utf8), "WebResourceMIMEType": "text/html",
                "WebResourceTextEncodingName": "UTF-8", "WebResourceURL": "https://example.com/", "WebResourceFrameName": "",
            ]
            try PropertyListSerialization.data(fromPropertyList: ["WebMainResource": page], format: .binary, options: 0).write(to: archive)
            check(((try? Engine.loadDoc(archive))?.string ?? "").contains("Saved page"), "a web archive is read")
            let html = dir.appendingPathComponent("page.html")
            try "<html><body><img src='https://example.invalid/pixel.png'><h1>Hello page</h1></body></html>"
                .write(to: html, atomically: true, encoding: .utf8)
            check(try Engine.loadDoc(html).string.contains("Hello page"), "an HTML page is read")
            check(try String(contentsOf: Engine.convertDoc(html, to: "txt"), encoding: .utf8).contains("Hello page"), "an HTML page converts with textutil")

            let box = dir.appendingPathComponent("box")
            try fm.createDirectory(at: box, withIntermediateDirectories: true)
            let alpha = box.appendingPathComponent("a.txt"), dash = box.appendingPathComponent("-m")
            try "alpha".write(to: alpha, atomically: true, encoding: .utf8)
            try "dash".write(to: dash, atomically: true, encoding: .utf8)
            let opened = try Engine.extract(Engine.zip([alpha, dash]))
            check(fm.fileExists(atPath: alpha.path) && fm.fileExists(atPath: dash.path), "zipping leaves the originals in place")
            let back = (try? String(contentsOf: opened.appendingPathComponent("a.txt"), encoding: .utf8)) ?? ""
            let backDash = (try? String(contentsOf: opened.appendingPathComponent("-m"), encoding: .utf8)) ?? ""
            check(back == "alpha" && backDash == "dash", "ZIP then Extract gives back both files (got \"\(back)\", \"\(backDash)\")")
            let site = dir.appendingPathComponent("far/site")
            try fm.createDirectory(at: site, withIntermediateDirectories: true)
            try "inner".write(to: site.appendingPathComponent("index.txt"), atomically: true, encoding: .utf8)
            let mixed = try Engine.extract(Engine.zip([site, alpha]))
            let inner = (try? String(contentsOf: mixed.appendingPathComponent("site/index.txt"), encoding: .utf8)) ?? ""
            let loose = (try? String(contentsOf: mixed.appendingPathComponent("a.txt"), encoding: .utf8)) ?? ""
            check(inner == "inner" && loose == "alpha", "ZIP of items from two folders keeps the folder's insides (got \"\(inner)\", \"\(loose)\")")
            let twin = dir.appendingPathComponent("far/a.txt")
            try "twin".write(to: twin, atomically: true, encoding: .utf8)
            check((try? Engine.zip([alpha, twin])) == nil, "ZIP refuses two items with the same name")

            let before = dir.appendingPathComponent("before.pdf"), after = dir.appendingPathComponent("after.pdf")
            try Data(count: 10).write(to: before)
            try Data(count: 20).write(to: after)
            check((try? Engine.shrunk(after, from: before)) == nil && !fm.fileExists(atPath: after.path), "a compressed file that came out bigger is removed")
            check((try? Engine.shrunk(before, from: sheet)) == before, "a compressed file that came out smaller is kept")

            let hires = dir.appendingPathComponent("hires.wav")
            if let format = AVAudioFormat(standardFormatWithSampleRate: 96000, channels: 2),
               let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 9600) {
                buffer.frameLength = 9600
                let file = try AVAudioFile(forWriting: hires, settings: [
                    AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 96000, AVNumberOfChannelsKey: 2,
                    AVLinearPCMBitDepthKey: 24, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
                ])
                try file.write(from: buffer)
            }
            do {
                _ = try Engine.afconvert(hires, ext: "m4a", args: ["-f", "m4af", "-d", "aac", "-b", "256000"])
            } catch {
                failures.append("a 96 kHz recording becomes an M4A (got \(error.localizedDescription))")
            }

            let wide = try makePNG(in: dir, "wide.png", 4000, 300) { ctx in
                ctx.setFillColor(CGColor(gray: 1, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: 4000, height: 300))
                ctx.setFillColor(CGColor(gray: 0, alpha: 1)); ctx.fill(CGRect(x: 1000, y: 300 - 100 - 50, width: 500, height: 50))
            }
            let found = try Engine.contentRect(Engine.loadImage(wide)) ?? .zero
            let onInk = abs(found.minX - 1000) <= 4 && abs(found.minY - 100) <= 4 && abs(found.width - 500) <= 8 && abs(found.height - 50) <= 8
            check(onInk, "the trimmed edges of a big picture land on the ink (got \(found))")

            let band = try makePNG(in: dir, "band.png", 8000, 7) { ctx in
                ctx.setFillColor(CGColor(gray: 1, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: 8000, height: 7))
                ctx.setFillColor(CGColor(gray: 0, alpha: 1)); ctx.fill(CGRect(x: 1000, y: 0, width: 1000, height: 7))
            }
            let full = try Engine.contentRect(Engine.loadImage(band)) ?? .zero
            check(full.minY == 0 && full.height == 7, "the trimmed edges keep ink touching the edge of a huge picture (got \(full))")

            let fitted = try Engine.pixelSize(Engine.resizeImage(sheet, fitting: 16, 9))
            check(fitted.map { $0 == (12, 9) } == true, "1080p fits both sides (got \(String(describing: fitted)))")

            check(!Engine.sourceHasAlpha(at("shot.nef")) && !Engine.sourceHasAlpha(sideways) && Engine.sourceHasAlpha(pair),
                  "RAW and JPEG count as opaque, a transparent PNG doesn't")

            let anim = dir.appendingPathComponent("anim.gif")
            let second = try makePNG(in: dir, "second.png", 2, 1) { ctx in
                ctx.setFillColor(blue); ctx.fill(CGRect(x: 0, y: 0, width: 2, height: 1))
            }
            let delay = [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 0.1]] as CFDictionary
            if let gif = CGImageDestinationCreateWithURL(anim as CFURL, "com.compuserve.gif" as CFString, 2, nil) {
                CGImageDestinationAddImage(gif, try Engine.flatten(Engine.loadImage(pair)), delay)
                CGImageDestinationAddImage(gif, try Engine.flatten(Engine.loadImage(second)), delay)
                CGImageDestinationFinalize(gif)
            }
            let frames = CGImageSourceCreateWithURL(anim as CFURL, nil).map(CGImageSourceGetCount) ?? 0
            check(frames == 2, "the test GIF has two frames (got \(frames))")
            check((try? Engine.rotateImage(anim)) == nil, "Rotate refuses an animated GIF")
            let apng = dir.appendingPathComponent("anim.png")
            let apngDelay = [kCGImagePropertyPNGDictionary: [kCGImagePropertyAPNGDelayTime: 0.1]] as CFDictionary
            if let dest = CGImageDestinationCreateWithURL(apng as CFURL, "public.png" as CFString, 2, nil) {
                CGImageDestinationAddImage(dest, try Engine.loadImage(pair), apngDelay)
                CGImageDestinationAddImage(dest, try Engine.loadImage(second), apngDelay)
                CGImageDestinationFinalize(dest)
            }
            check(frameCount(apng) == 2 && (try? Engine.rotateImage(apng)) == nil, "Rotate refuses an animated PNG (\(frameCount(apng)) frames)")

            let broken = dir.appendingPathComponent("broken.png")
            fm.createFile(atPath: broken.path, contents: Data("not a picture".utf8))
            do {
                _ = try Catalog.each(Engine.flipImage)([broken, pair])
                failures.append("a batch with a broken file must report it")
            } catch let partial as PartialFailure {
                check(partial.made.count == 1 && partial.message.hasPrefix("1 of 2 done"), "a batch reports how far it got (got \(partial.message))")
            } catch {
                failures.append("a batch with a broken file reports how far it got (got \(error.localizedDescription))")
            }

            let pages = try Engine.folder(sheet, suffix: " pages")
            fm.createFile(atPath: pages.appendingPathComponent("sheet 1.png").path, contents: Data([1]))
            _ = try? Engine.producing(pages) { throw ConvmogError("disk full") }
            check(!fm.fileExists(atPath: pages.path), "a failed multi-page export removes its folder")

            let code = dir.appendingPathComponent("app.ts")
            try "export const answer = 42\n".write(to: code, atomically: true, encoding: .utf8)
            var packets = [UInt8](repeating: 0, count: 376)
            packets[0] = 0x47
            packets[188] = 0x47
            let stream = dir.appendingPathComponent("clip.ts")
            try Data(packets).write(to: stream)
            check(Catalog.kind(code) == .other && !Catalog.wantsFFmpeg([code]) && Catalog.kind(stream) == .video,
                  "TypeScript isn't mistaken for video, a transport stream is video")

            if let strip = try Engine.canvas(2000, 30).makeImage(), let square = try Engine.canvas(400, 400).makeImage() {
                let thin = CropView(frame: NSRect(x: 0, y: 0, width: 520, height: 7.8), image: strip, start: CGRect(x: 0, y: 0, width: 1, height: 1))
                thin.mouseDown(with: mouse(.leftMouseDown, 2, 4))
                thin.mouseDragged(with: mouse(.leftMouseDragged, 100, 4))
                thin.mouseUp(with: mouse(.leftMouseUp, 100, 4))
                check(abs(thin.area.minX - 100.0 / 520) < 0.01 && abs(thin.area.height - 1) < 0.01,
                      "a crop area on a thin banner resizes and stays inside the picture (got \(thin.area))")
                let small = CropView(frame: NSRect(x: 0, y: 0, width: 400, height: 400), image: square,
                                     start: CGRect(x: 0.5, y: 0.5, width: 15.0 / 400, height: 15.0 / 400))
                small.mouseDown(with: mouse(.leftMouseDown, 207.5, 192.5))
                small.mouseDragged(with: mouse(.leftMouseDragged, 257.5, 242.5))
                small.mouseUp(with: mouse(.leftMouseUp, 257.5, 242.5))
                check(abs(small.area.minX - 0.625) < 0.01 && abs(small.area.width - 15.0 / 400) < 0.001,
                      "a small crop area moves when dragged from its middle (got \(small.area))")
            }

            let wheel = WheelView(frame: NSRect(x: 0, y: 0, width: WheelView.size, height: WheelView.size))
            let formats = [Catalog.format("JPG", "", { $0 }), Catalog.format("PNG", "", { $0 })]
            let tools = [Catalog.tool("Crop", "crop", "", { $0 }), Catalog.tool("Flip", "arrow.left.and.right", "", { $0 })]
            let mid = WheelView.size / 2
            wheel.configure(urls: [pair], actions: tools, toolsMode: true, canSwitch: true)
            _ = wheel.track(at: NSPoint(x: mid, y: mid + 120))
            wheel.setActions(formats, toolsMode: false, canSwitch: true, animated: true)
            check(wheel.dropTarget?.label == "Crop", "letting go of ⌥ just before the drop keeps the tool you aimed at")
            _ = wheel.track(at: NSPoint(x: mid, y: mid - 120))
            check(wheel.dropTarget?.label == "PNG", "moving after the switch drops on the wedge under the pointer (got \(wheel.dropTarget?.label ?? "none"))")
            wheel.setActions(tools, toolsMode: true, canSwitch: true, animated: true)
            check(wheel.dropTarget == nil, "pressing ⌥ doesn't keep the format you were on (got \(wheel.dropTarget?.label ?? "none"))")

            let pdf = try Engine.mergeToPDF([sheet])
            for degrees in [0, 90, 180, 270] {
                let doc = try Engine.openPDF(pdf)
                doc.page(at: 0)?.rotation = degrees
                let turned = try Engine.writePDF(doc, to: dir.appendingPathComponent("turned-\(degrees).pdf"))
                let picked = try Engine.cropPreview(turned).start
                guard let page = try Engine.openPDF(Engine.crop(turned, to: picked)).page(at: 0) else {
                    failures.append("the cropped \(degrees)° PDF has no page")
                    continue
                }
                let ink = darkShare(try rgba(Engine.render(page)))
                check(ink > 0.85, "a page turned \(degrees)° crops to what was picked (\(Int(ink * 100))% of it is the block)")
            }
        } catch {
            failures.append("engine check threw: \(error.localizedDescription)")
        }

        let svg = Catalog.svgReadable ? "SVG logos supported" : "SVG logos not readable on this macOS"
        print(failures.isEmpty ? "selftest: ok · \(svg)" : "selftest: FAILED\n  " + failures.joined(separator: "\n  "))
        return failures.isEmpty
    }

    private static func mouse(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat) -> NSEvent {
        NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: y), modifierFlags: [], timestamp: 0, windowNumber: 0,
                           context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
    }

    private static func frameCount(_ url: URL) -> Int {
        CGImageSourceCreateWithURL(url as CFURL, nil).map(CGImageSourceGetCount) ?? 0
    }

    private static func fitted(_ icon: URL) throws -> Bool {
        guard let s = CGImageSourceCreateWithURL(icon as CFURL, nil),
              let big = (0..<CGImageSourceGetCount(s)).compactMap({ CGImageSourceCreateImageAtIndex(s, $0, nil) }).max(by: { $0.width < $1.width })
        else { return false }
        let px = try rgba(big), w = big.width, h = big.height
        return px[(w / 2) * 4 + 3] == 0 && px[((h / 2) * w + w / 2) * 4] > 200
    }

    private static func makePNG(in dir: URL, _ name: String, _ w: Int, _ h: Int, _ paint: (CGContext) -> Void) throws -> URL {
        let ctx = try Engine.canvas(w, h)
        paint(ctx)
        guard let image = ctx.makeImage() else { throw ConvmogError("couldn't draw \(name)") }
        let url = dir.appendingPathComponent(name)
        try Engine.writeImage(image, to: url, uti: "public.png")
        return url
    }

    private static func darkShare(_ bytes: [UInt8]) -> Double {
        var dark = 0
        for i in stride(from: 0, to: bytes.count, by: 4) where bytes[i] < 80 && bytes[i + 1] < 80 && bytes[i + 2] < 80 { dark += 1 }
        return bytes.isEmpty ? 0 : Double(dark) / Double(bytes.count / 4)
    }

    private static func rgba(_ url: URL) throws -> [UInt8] {
        try rgba(Engine.loadImage(url))
    }

    private static func rgba(_ image: CGImage) throws -> [UInt8] {
        let w = image.width, h = image.height
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        let drawn = bytes.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drawn else { throw ConvmogError("couldn't read the test picture") }
        return bytes
    }
}
