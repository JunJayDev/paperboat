import AppKit
import AVFoundation
import PaperboatKit

/// `--folders`: a Mac's folders, made up. A tree in a temporary folder of
/// its own, made afresh at the first device's hello, served by the same
/// `FolderServer` as Paperboat Host's, over that tree only: a home folder
/// with Desktop, Documents, Downloads, Movies, Music and Pictures, and a
/// disk under Volumes. In it: pictures, a PDF, a short silent film and a
/// nearly silent sound it makes itself, 48 MB of counting bytes (byte i is
/// i % 251) for reading in pieces, and a link that points out of the tree,
/// which must be refused. Names are in Chinese with `--demo-language zh`.
///
/// Every request is printed. Moving to the Trash moves into a hidden folder
/// of the tree. Files sent into a folder are counted as any drop's, and
/// stand-ins of their names and sizes are put there (the bytes are not kept).
final class MockFolders {
    static let shared: MockFolders? = CommandLine.arguments.contains("--folders") ? MockFolders() : nil

    let root: URL
    let home: URL
    let volumes: URL
    private let chinese: Bool
    private let trashFolder: URL
    /// `--folder-read-delay <ms>`: each read answered this much later, as
    /// over a slow link, so that a download's progress can be watched.
    private let readDelay: Double
    /// A server for each device that asked, by `MockClient.number`.
    private var servers: [Int: (server: FolderServer, connection: PaperboatConnection)] = [:]

    private init() {
        let arguments = CommandLine.arguments
        let port = arguments.firstIndex(of: "--port").flatMap { arguments.count > $0 + 1 ? arguments[$0 + 1] : nil } ?? "default"
        chinese = arguments.firstIndex(of: "--demo-language").map { arguments.count > $0 + 1 && arguments[$0 + 1] == "zh" } ?? false
        readDelay = (arguments.firstIndex(of: "--folder-read-delay").flatMap { arguments.count > $0 + 1 ? Double(arguments[$0 + 1]) : nil } ?? 0) / 1000
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("PaperboatMock-folders-\(port)", isDirectory: true)
        // Made afresh: what a test before renamed, moved or sent is gone.
        try? FileManager.default.removeItem(at: base)
        root = base.appendingPathComponent("Mac", isDirectory: true)
        home = root.appendingPathComponent("Users/ada", isDirectory: true)
        volumes = root.appendingPathComponent("Volumes", isDirectory: true)
        trashFolder = root.appendingPathComponent(".Trash", isDirectory: true)
        let started = Date()
        make(outside: base.appendingPathComponent("Outside", isDirectory: true))
        print("mock: folders: made-up tree in \(root.path) (\(String(format: "%.1f", Date().timeIntervalSince(started))) s)")
    }

    private func name(_ en: String, _ zh: String) -> String { chinese ? zh : en }

    private var placeFolders: [(FolderPlace.Kind, String)] {
        [(.desktop, name("Desktop", "桌面")), (.documents, name("Documents", "文稿")), (.downloads, name("Downloads", "下载")),
         (.movies, name("Movies", "影片")), (.music, name("Music", "音乐")), (.pictures, name("Pictures", "图片"))]
    }

    private var disk: String { name("Backup Disk", "备份磁盘") }

    func places() -> [FolderPlace] {
        var places = [FolderPlace(kind: .home, name: "ada", path: real(home))]
        for (kind, folder) in placeFolders {
            places.append(FolderPlace(kind: kind, name: folder, path: real(home.appendingPathComponent(folder))))
        }
        places.append(FolderPlace(kind: .volume, name: disk, path: real(volumes.appendingPathComponent(disk))))
        return places
    }

    private func real(_ url: URL) -> String { FolderAccess.real(url.path) ?? url.path }

    // MARK: Serving

    /// A device taken on: folders offered, and served if it asked.
    func welcome(_ client: MockClient, _ hello: Hello, _ welcome: inout Welcome) {
        welcome.folders = true
        servers = servers.filter { !$0.value.connection.isClosed }
        guard hello.folders == true else { return print("mock: folders: \(client.name) does not ask for folders") }
        let trash = trashFolder
        let setup = FolderServer.Setup(roots: [home, volumes], disks: volumes, places: { [weak self] in self?.places() ?? [] }, trash: { url in
            try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: url, to: FileIntake.unused(url.lastPathComponent, in: trash))
        }, log: { print("mock: \($0)") })
        servers[client.number] = (FolderServer(setup, connection: client.connection), client.connection)
    }

    /// `register`: counts a checked upload's bytes as a drop's.
    func handle(_ request: FolderRequest, from client: MockClient, register: (FileDrop) -> Void) {
        print("mock: folders from \(client.name): \(Self.describe(request))")
        guard let server = servers[client.number]?.server else {
            return print("mock: folders: \(client.name) did not ask for folders in its hello")
        }
        if case .read = request, readDelay > 0 {
            return DispatchQueue.global().asyncAfter(deadline: .now() + readDelay) { server.handle(request) }
        }
        guard case .upload(let drop) = request else { return server.handle(request) }
        guard let checked = server.checkUpload(drop), let folder = checked.folder else {
            return client.send(.filesDropped(FileDropResult(id: drop.id, saved: false, taken: false)))
        }
        // Stand-ins, so that the folder lists them once the bytes are in.
        var placed: [URL] = []
        for file in checked.files {
            let url = FileIntake.unused(FileDrop.safeName(file.name), in: URL(fileURLWithPath: folder, isDirectory: true), also: placed)
            FileManager.default.createFile(atPath: url.path, contents: nil)
            if let handle = try? FileHandle(forWritingTo: url) {
                try? handle.truncate(atOffset: UInt64(file.size))
                try? handle.close()
            }
            placed.append(url)
        }
        print("mock: folders: upload \(drop.id) into \(folder) as \(placed.map(\.lastPathComponent).joined(separator: ", "))")
        register(checked)
    }

    static func describe(_ request: FolderRequest) -> String {
        switch request {
        case .places: return "places"
        case .list(let path): return "list \(path)"
        case .read(let read): return "read \(read.id) \((read.path as NSString).lastPathComponent) at \(read.offset), \(read.length) bytes"
        case .thumbnails(let request): return "thumbnails \(request.side) px for \(request.paths.map { ($0 as NSString).lastPathComponent })"
        case .action(let action):
            switch action.kind {
            case .newFolder(let folder, let name): return "new folder \(name) in \(folder)"
            case .rename(let path, let name): return "rename \(path) to \(name)"
            case .trash(let paths): return "move to the Trash \(paths)"
            }
        case .upload(let drop): return "upload \(drop.id) into \(drop.folder ?? "nothing"): \(drop.files.map { "\($0.name) (\($0.size))" })"
        }
    }

    // MARK: The tree

    private func make(outside: URL) {
        let files = FileManager.default
        for (_, folder) in placeFolders {
            try? files.createDirectory(at: home.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        let desktop = home.appendingPathComponent(placeFolders[0].1)
        let documents = home.appendingPathComponent(placeFolders[1].1)
        let downloads = home.appendingPathComponent(placeFolders[2].1)
        let movies = home.appendingPathComponent(placeFolders[3].1)
        let music = home.appendingPathComponent(placeFolders[4].1)
        let pictures = home.appendingPathComponent(placeFolders[5].1)

        write(name("Shopping List.txt", "购物清单.txt"), in: desktop, name("Bread\nOlive oil\nLemons\n", "面包\n橄榄油\n柠檬\n"))
        picture(name("Screenshot.png", "截屏.png"), in: desktop, hue: 0.58, label: name("Screenshot", "截屏"), png: true)

        pdf(name("Quarterly Report.pdf", "季度报告.pdf"), in: documents)
        let projects = documents.appendingPathComponent(name("Projects", "项目"))
        write(name("Plan.txt", "计划.txt"), in: projects, name("1. Sketch\n2. Build\n3. Ship\n", "1. 草图\n2. 制作\n3. 发布\n"))
        write(name("Ideas.txt", "想法.txt"), in: projects, name("A boat made of paper.\n", "一只纸船。\n"))
        let deeper = projects.appendingPathComponent(name("Archive", "归档"))
        write(name("Old Plan.txt", "旧计划.txt"), in: deeper, name("Kept for reference.\n", "留作参考。\n"))
        // A link out of the tree: listed, and refused when opened.
        write("secret.txt", in: outside, "Made-up text that must never reach a device.\n")
        try? files.createSymbolicLink(at: documents.appendingPathComponent(name("Outside Link", "外部链接")), withDestinationURL: outside)
        // Hidden: never listed.
        write(".hidden-note.txt", in: documents, "Hidden.\n")

        counting(name("Counting Bytes.bin", "计数字节.bin"), in: downloads, size: 48 << 20)
        write(name("Receipt.txt", "收据.txt"), in: downloads, name("Paid: 12.00\n", "已付：12.00\n"))

        // Two minutes take a while to draw: the film joins the folder when
        // it is done, a few seconds after the first device connects.
        let filmName = name("Harbor.mp4", "港口.mp4")
        DispatchQueue.global().async { self.film(filmName, in: movies, seconds: 120) }
        tone(name("Quiet Tone.m4a", "安静的音.m4a"), in: music, seconds: 20)

        let trip = pictures.appendingPathComponent(name("Trip", "旅行"))
        let shots = [(name("Beach", "海滩"), 0.08), (name("Hills", "山丘"), 0.3), (name("Lake", "湖"), 0.55),
                     (name("Forest", "森林"), 0.38), (name("Harbor", "港口"), 0.62), (name("Dusk", "黄昏"), 0.8)]
        for (label, hue) in shots { picture(label + ".jpg", in: trip, hue: hue, label: label) }
        picture(name("Sunset.jpg", "日落.jpg"), in: pictures, hue: 0.05, label: name("Sunset", "日落"))

        let backup = volumes.appendingPathComponent(disk)
        write(name("Read Me.txt", "说明.txt"), in: backup, name("Backups of made-up files.\n", "虚构文件的备份。\n"))
        picture(name("Old Photo.jpg", "旧照片.jpg"), in: backup.appendingPathComponent(name("Photos", "照片")), hue: 0.12,
                label: name("Old Photo", "旧照片"))
    }

    private func write(_ name: String, in folder: URL, _ text: String) {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? Data(text.utf8).write(to: folder.appendingPathComponent(name))
    }

    private func counting(_ name: String, in folder: URL, size: Int) {
        let url = folder.appendingPathComponent(name)
        FileManager.default.createFile(atPath: url.path, contents: nil)
        guard let handle = try? FileHandle(forWritingTo: url) else { return }
        defer { try? handle.close() }
        // 251 × 4096 bytes is a whole number of turns of the count.
        let block = Data((0..<(251 * 4096)).map { UInt8($0 % 251) })
        var left = size
        while left > 0 {
            let piece = block.prefix(left)
            try? handle.write(contentsOf: piece)
            left -= piece.count
        }
    }

    private func picture(_ name: String, in folder: URL, hue: Double, label: String, png: Bool = false) {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let size = NSSize(width: 1200, height: 800)
        let image = NSImage(size: size, flipped: false) { rect in
            let top = NSColor(hue: hue, saturation: 0.55, brightness: 0.95, alpha: 1)
            let bottom = NSColor(hue: hue, saturation: 0.8, brightness: 0.45, alpha: 1)
            NSGradient(starting: top, ending: bottom)?.draw(in: rect, angle: -90)
            NSColor(white: 1, alpha: 0.35).setFill()
            NSBezierPath(ovalIn: NSRect(x: rect.width * 0.62, y: rect.height * 0.55, width: 220, height: 220)).fill()
            let text = NSAttributedString(string: label, attributes: [
                .font: NSFont.systemFont(ofSize: 96, weight: .bold), .foregroundColor: NSColor.white,
            ])
            text.draw(at: NSPoint(x: 60, y: 60))
            return true
        }
        guard let tiff = image.tiffRepresentation, let bitmap = NSBitmapImageRep(data: tiff),
              let data = bitmap.representation(using: png ? .png : .jpeg, properties: [.compressionFactor: 0.8]) else { return }
        try? data.write(to: folder.appendingPathComponent(name))
    }

    private func pdf(_ name: String, in folder: URL) {
        var box = CGRect(x: 0, y: 0, width: 612, height: 792)
        guard let context = CGContext(folder.appendingPathComponent(name) as CFURL, mediaBox: &box, nil) else { return }
        let pages = [self.name("Quarterly Report", "季度报告"), self.name("Page Two", "第二页")]
        for (index, title) in pages.enumerated() {
            context.beginPDFPage(nil)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
            NSAttributedString(string: title, attributes: [.font: NSFont.systemFont(ofSize: 36, weight: .bold)])
                .draw(at: NSPoint(x: 72, y: 680))
            let body = self.name("Made-up figures for a made-up company. Page \(index + 1).",
                                 "虚构公司的虚构数字。第 \(index + 1) 页。")
            NSAttributedString(string: body, attributes: [.font: NSFont.systemFont(ofSize: 16)]).draw(at: NSPoint(x: 72, y: 640))
            NSColor.systemTeal.setFill()
            for bar in 0..<4 {
                NSRect(x: 72 + bar * 110, y: 200, width: 80, height: 60 + bar * 70).fill()
            }
            NSGraphicsContext.restoreGraphicsState()
            context.endPDFPage()
        }
        context.closePDF()
    }

    /// A film without sound: the second it is at, large, and a bar that
    /// crosses the picture every second, so that a seek can be read off it.
    private func film(_ name: String, in folder: URL, seconds: Int) {
        let started = Date()
        let url = folder.appendingPathComponent(".\(name).part")
        defer {
            try? FileManager.default.moveItem(at: url, to: folder.appendingPathComponent(name))
            print("mock: folders: \(name) written (\(String(format: "%.1f", Date().timeIntervalSince(started))) s)")
        }
        let (width, height, rate) = (640, 360, 15)
        guard let writer = try? AVAssetWriter(outputURL: url, fileType: .mp4) else { return }
        // The index at the front: a player reading pieces needs it first.
        writer.shouldOptimizeForNetworkUse = true
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 2_000_000, AVVideoMaxKeyFrameIntervalKey: rate],
        ])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
        ])
        writer.add(input)
        guard writer.startWriting() else { return print("mock: folders: no film: \(writer.error.map { "\($0)" } ?? "?")") }
        writer.startSession(atSourceTime: .zero)
        for frame in 0..<(seconds * rate) {
            while !input.isReadyForMoreMediaData { usleep(1000) }
            guard let pool = adaptor.pixelBufferPool else { break }
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
            guard let buffer else { break }
            draw(into: buffer, second: Double(frame) / Double(rate), width: width, height: height)
            adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: CMTimeScale(rate)))
        }
        input.markAsFinished()
        let done = DispatchSemaphore(value: 0)
        writer.finishWriting { done.signal() }
        done.wait()
    }

    private func draw(into buffer: CVPixelBuffer, second: Double, width: Int, height: Int) {
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let context = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return }
        let whole = Int(second)
        context.setFillColor(NSColor(hue: Double(whole % 10) / 10, saturation: 0.5, brightness: 0.35, alpha: 1).cgColor)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(NSColor.white.withAlphaComponent(0.8).cgColor)
        context.fill(CGRect(x: (second - Double(whole)) * Double(width - 40), y: 20, width: 40, height: 16))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        NSAttributedString(string: String(format: "%02d s", whole), attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 150, weight: .bold), .foregroundColor: NSColor.white,
        ]).draw(at: NSPoint(x: 130, y: 100))
        NSGraphicsContext.restoreGraphicsState()
        // Grain along the top, new each frame: the film takes the bytes a
        // real one of its length does (about 7 MB), so that reads of a few
        // pieces are seen to be parts of it.
        guard let base = CVPixelBufferGetBaseAddress(buffer)?.assumingMemoryBound(to: UInt8.self) else { return }
        var seed = UInt32(truncatingIfNeeded: Int(second * 1000) &+ 1) &* 2_654_435_761
        for row in 0..<60 {
            let line = base + row * CVPixelBufferGetBytesPerRow(buffer)
            for x in 0..<width {
                seed ^= seed << 13; seed ^= seed >> 17; seed ^= seed << 5
                let grey = UInt8(truncatingIfNeeded: seed)
                line[x * 4] = grey; line[x * 4 + 1] = grey; line[x * 4 + 2] = grey
            }
        }
    }

    /// A tone too quiet to hear: something to play without a sound in the room.
    private func tone(_ name: String, in folder: URL, seconds: Int) {
        let url = folder.appendingPathComponent(name)
        let rate = 44_100.0
        guard let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1),
              let file = try? AVAudioFile(forWriting: url, settings: [
                  AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: rate, AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 64_000,
              ]) else { return }
        let frames = AVAudioFrameCount(rate)
        for second in 0..<seconds {
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return }
            buffer.frameLength = frames
            let samples = buffer.floatChannelData![0]
            for index in 0..<Int(frames) {
                let time = Double(second) + Double(index) / rate
                samples[index] = Float(0.0005 * sin(2 * .pi * 440 * time))
            }
            try? file.write(from: buffer)
        }
    }
}
