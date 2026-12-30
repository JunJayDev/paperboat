import AppKit
import PaperboatKit

/// The mock's sound remote, for a client that says `Hello.soundRemote`: a
/// made-up output (volume, mute, three devices), made-up apps playing with
/// this Mac's icons for them, and, while a device listens, a quiet tone as
/// their sound, in the same sound frames the stage's sound travels in.
/// Nothing on this Mac is touched: every command is printed and changes
/// only the made-up state, which goes back to every client watching, as a
/// real host's does when the Mac changes.
///
///   --listen-tone <Hz>     the listened sound's pitch (660)
///   --listen-denied        listening is answered with "not allowed", as a
///                          host that may not record the Mac's sound
///
/// Play/Pause pauses and resumes the made-up Music, so the list of apps
/// playing changes. While a device listens, leave `--sound` out: the stage's
/// tone and the listened one would arrive as two streams, which a real host
/// never sends. Main queue.
final class MockSoundRemote {
    static let shared = MockSoundRemote()

    private struct App {
        let pid: Int32
        let name: String
        let bundleID: String
        let path: String
    }

    private let apps = [
        App(pid: 301, name: "Music", bundleID: "com.apple.Music", path: "/System/Applications/Music.app"),
        App(pid: 302, name: "Safari", bundleID: "com.apple.Safari", path: "/Applications/Safari.app"),
        App(pid: 303, name: "Podcasts", bundleID: "com.apple.podcasts", path: "/System/Applications/Podcasts.app"),
    ]
    /// The store pictures' Mac (`--demo-windows`) is a Mac Studio.
    private static let ownSpeakers: String = {
        let arguments = CommandLine.arguments
        guard arguments.contains("--demo-windows") else { return "MacBook Pro Speakers" }
        let chinese = arguments.firstIndex(of: "--demo-language").map { arguments.count > $0 + 1 && arguments[$0 + 1] == "zh" } ?? false
        return chinese ? "Mac Studio扬声器" : "Mac Studio Speakers"
    }()
    private var playing: Set<Int32> = [301, 302]
    private var state = SoundState(volume: 0.5, muted: false, output: "mock-speakers", outputs: [
        SoundOutput(id: "mock-speakers", name: MockSoundRemote.ownSpeakers),
        SoundOutput(id: "mock-airpods", name: "AirPods Pro"),
        SoundOutput(id: "mock-display", name: "Studio Display Speakers"),
    ])

    /// A device that watches, and the icons it has been sent.
    private final class Client {
        let connection: PaperboatConnection
        let name: String
        var watching = false
        var icons: Set<Int32> = []
        var listen: SoundListen?
        var tone: ToneGenerator?
        var toneStarted = 0.0
        var toneSent = 0
        var seq: UInt32 = 0

        init(_ connection: PaperboatConnection, name: String) {
            self.connection = connection
            self.name = name
        }
    }
    private var clients: [Client] = []
    private var timer: Timer?
    private let frequency: Double
    private let denied: Bool
    private var iconCache: [Int32: Data] = [:]

    private init() {
        let arguments = CommandLine.arguments
        let tone = arguments.firstIndex(of: "--listen-tone").flatMap { arguments.indices.contains($0 + 1) ? Double(arguments[$0 + 1]) : nil }
        frequency = tone ?? 660
        denied = arguments.contains("--listen-denied")
    }

    private func client(_ connection: PaperboatConnection, name: String) -> Client {
        clients.removeAll { $0.connection.isClosed }
        if let known = clients.first(where: { $0.connection === connection }) { return known }
        let client = Client(connection, name: name)
        clients.append(client)
        return client
    }

    func handle(_ message: ClientMessage, from connection: PaperboatConnection, name: String) {
        let client = client(connection, name: name)
        switch message {
        case .soundWatch(let on):
            print("mock: sound watch \(on ? "on" : "off") for \(name)")
            client.watching = on
            guard on else { return }
            client.connection.send(HostMessage.soundState(state))
            sendApps(to: client)
        case .soundVolume(let volume):
            guard let volume = SoundState.volume(volume) else { return print("mock: sound volume refused: \(volume)") }
            print("mock: sound volume \(String(format: "%.2f", volume))")
            state.volume = volume
            changed()
        case .soundMute(let muted):
            print("mock: sound mute \(muted ? "on" : "off")")
            state.muted = muted
            changed()
        case .soundOutput(let id):
            guard state.outputs.contains(where: { $0.id == id }) else { return print("mock: sound output refused: \(id)") }
            print("mock: sound output \(id)")
            state.output = id
            changed()
        case .soundKey(let key):
            print("mock: sound key \(key.rawValue)")
            // Music answers Play/Pause, as it does on a Mac.
            if key == .playPause {
                if playing.contains(301) { playing.remove(301) } else { playing.insert(301) }
                appsChanged()
            }
        case .nowPlaying:
            // Music keeps what it played last, playing or not.
            let playing = NowPlaying(playing: playing.contains(301), title: "Clair de Lune", artist: "Debussy")
            print("mock: now playing \(playing.playing == true ? "yes" : "no")")
            client.connection.send(HostMessage.nowPlaying(playing))
        case .soundListen(let listen):
            if let app = listen?.app, !apps.contains(where: { $0.pid == app }) {
                print("mock: sound listen refused: no app \(app)")
                return client.connection.send(HostMessage.soundListening(listening(of: client)))
            }
            let what = listen.map { $0.app.map { app in self.apps.first { $0.pid == app }?.name ?? "\(app)" } ?? "all" } ?? "off"
            print("mock: sound listen \(what)\(listen?.muteOnMac == true ? ", muted on the Mac" : "") for \(name)")
            client.listen = listen
            client.tone = nil
            client.connection.send(HostMessage.soundListening(listening(of: client)))
            appsChanged()
            updateTimer()
        default:
            break
        }
    }

    /// As the host says it: what is listened to, and with `--listen-denied`
    /// that it may not be recorded (the request stays, as the host keeps it
    /// for when the permission comes).
    private func listening(of client: Client) -> SoundListening {
        SoundListening(listen: client.listen, problem: denied && client.listen != nil ? .notAllowed : nil)
    }

    /// The made-up output changed: every watching device hears of it.
    private func changed() {
        clients.removeAll { $0.connection.isClosed }
        for client in clients where client.watching { client.connection.send(HostMessage.soundState(state)) }
    }

    private func appsChanged() {
        clients.removeAll { $0.connection.isClosed }
        for client in clients where client.watching { sendApps(to: client) }
    }

    /// The apps playing, and those listened to; each icon once per device.
    private func sendApps(to client: Client) {
        let kept = Set(clients.compactMap { $0.listen?.app })
        let list = apps.filter { playing.contains($0.pid) || kept.contains($0.pid) }.map { app -> SoundApp in
            let icon = client.icons.insert(app.pid).inserted ? icon(of: app) : nil
            return SoundApp(pid: app.pid, name: app.name, bundleID: app.bundleID, icon: icon)
        }
        print("mock: sound apps \(list.map(\.name)) to \(client.name)")
        client.connection.send(HostMessage.soundApps(list))
    }

    /// The app's icon as this Mac has it, 128 pixels square.
    private func icon(of app: App) -> Data? {
        if let cached = iconCache[app.pid] { return cached }
        // Safari is a link into the system's own volume; a link's icon wears an arrow.
        let path = (app.path as NSString).resolvingSymlinksInPath
        let image = FileManager.default.fileExists(atPath: path)
            ? NSWorkspace.shared.icon(forFile: path) : NSWorkspace.shared.icon(for: .applicationBundle)
        let side = 128
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8,
                                         samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                         bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        image.draw(in: NSRect(x: 0, y: 0, width: side, height: side))
        NSGraphicsContext.restoreGraphicsState()
        let png = rep.representation(using: .png, properties: [:])
        iconCache[app.pid] = png
        return png
    }

    // MARK: The listened sound

    private func updateTimer() {
        let needed = !denied && clients.contains { $0.listen != nil }
        if needed, timer == nil {
            timer = Timer.scheduledTimer(withTimeInterval: 0.01, repeats: true) { [weak self] _ in self?.tick() }
        } else if !needed {
            timer?.invalidate()
            timer = nil
        }
    }

    /// A quiet stereo tone in pieces of 20 ms, paced as a capture delivers
    /// them, while what is listened to plays: all of the Mac's sound, or an
    /// app that is playing. A paused app sends nothing, as a real capture
    /// stops sending after a moment of silence.
    private func tick() {
        let now = uptime()
        let gone = clients.filter { $0.connection.isClosed }
        if !gone.isEmpty {
            gone.forEach { print("mock: sound listen ended: \($0.name) is gone") }
            clients.removeAll { $0.connection.isClosed }
            updateTimer()
        }
        for client in clients {
            guard let listen = client.listen, listen.app.map(playing.contains) ?? true else {
                client.tone = nil
                continue
            }
            if client.tone == nil {
                client.tone = ToneGenerator(frequency: frequency, amplitude: 0.03, sampleRate: 48000)
                client.toneStarted = now
                client.toneSent = 0
            }
            let piece = 960, seconds = Double(piece) / 48000
            while Double(client.toneSent) * seconds <= now - client.toneStarted {
                client.toneSent += 1
                client.seq &+= 1
                guard let mono = client.tone?.next(piece) else { break }
                let stereo = mono.flatMap { [$0, $0] }
                guard let samples = stereo.withUnsafeBufferPointer({ PCM.s16(from: [$0], channels: 2) }) else { break }
                let header = AudioFrameHeader(seq: client.seq, captureTime: UInt64(now * 1e9), sampleRate: 48000,
                                              channels: 2, codec: .pcm16)
                client.connection.send(.audio, header.encoded(with: samples))
            }
        }
    }
}
