import CoreAudioTypes
import XCTest
@testable import PaperboatKit

final class SoundRemoteMessageTests: XCTestCase {
    private func roundTrip(_ message: ClientMessage) throws -> ClientMessage {
        try JSONDecoder().decode(ClientMessage.self, from: JSONEncoder().encode(message))
    }

    private func roundTrip(_ message: HostMessage) throws -> HostMessage {
        try JSONDecoder().decode(HostMessage.self, from: JSONEncoder().encode(message))
    }

    func testClientMessagesRoundTrip() throws {
        guard case .soundWatch(true) = try roundTrip(.soundWatch(true)) else { return XCTFail("watch") }
        guard case .soundVolume(let volume) = try roundTrip(.soundVolume(0.25)) else { return XCTFail("volume") }
        XCTAssertEqual(volume, 0.25)
        guard case .soundMute(true) = try roundTrip(.soundMute(true)) else { return XCTFail("mute") }
        guard case .soundOutput("BuiltInSpeakerDevice") = try roundTrip(.soundOutput("BuiltInSpeakerDevice")) else {
            return XCTFail("output")
        }
        for key in MediaKey.allCases {
            guard case .soundKey(let decoded) = try roundTrip(.soundKey(key)) else { return XCTFail("key") }
            XCTAssertEqual(decoded, key)
        }
        guard case .soundListen(let app) = try roundTrip(.soundListen(SoundListen(app: 812, muteOnMac: true))) else {
            return XCTFail("listen")
        }
        XCTAssertEqual(app, SoundListen(app: 812, muteOnMac: true))
        guard case .soundListen(let all) = try roundTrip(.soundListen(SoundListen(app: nil, muteOnMac: false))) else {
            return XCTFail("listen to all")
        }
        XCTAssertEqual(all, SoundListen(app: nil, muteOnMac: false))
        guard case .soundListen(nil) = try roundTrip(.soundListen(nil)) else { return XCTFail("stop listening") }
    }

    func testHostMessagesRoundTrip() throws {
        let state = SoundState(volume: 0.4, muted: false, output: "a",
                               outputs: [SoundOutput(id: "a", name: "MacBook Pro Speakers"), SoundOutput(id: "b", name: "AirPods")])
        guard case .soundState(let decoded) = try roundTrip(.soundState(state)) else { return XCTFail("state") }
        XCTAssertEqual(decoded, state)
        // An HDMI output: no volume, no mute.
        let fixed = SoundState(volume: nil, muted: nil, output: "hdmi", outputs: [SoundOutput(id: "hdmi", name: "LG")])
        guard case .soundState(let decodedFixed) = try roundTrip(.soundState(fixed)) else { return XCTFail("fixed") }
        XCTAssertEqual(decodedFixed, fixed)

        let apps = [SoundApp(pid: 812, name: "Music", bundleID: "com.apple.Music", icon: Data([0x89, 0x50, 0x4E, 0x47])),
                    SoundApp(pid: 900, name: "Safari")]
        guard case .soundApps(let decodedApps) = try roundTrip(.soundApps(apps)) else { return XCTFail("apps") }
        XCTAssertEqual(decodedApps, apps)

        let listening = SoundListening(listen: SoundListen(app: nil, muteOnMac: true), problem: .notAllowed)
        guard case .soundListening(let decodedListening) = try roundTrip(.soundListening(listening)) else {
            return XCTFail("listening")
        }
        XCTAssertEqual(decodedListening, listening)
    }

    func testCapabilitiesAreOptionalBothWays() throws {
        var hello = Hello(version: Paperboat.protocolVersion, clientName: "iPhone")
        hello.soundRemote = true
        let decodedHello = try JSONDecoder().decode(Hello.self, from: JSONEncoder().encode(hello))
        XCTAssertEqual(decodedHello.soundRemote, true)
        // From a client or a host that knows nothing of it.
        let older = try JSONDecoder().decode(Hello.self, from: Data(#"{"version":5,"clientName":"iPad"}"#.utf8))
        XCTAssertNil(older.soundRemote)

        var welcome = Welcome(version: Paperboat.protocolVersion, hostName: "Mac", screenRecording: true, accessibility: true)
        welcome.soundRemote = true
        let decodedWelcome = try JSONDecoder().decode(Welcome.self, from: JSONEncoder().encode(welcome))
        XCTAssertEqual(decodedWelcome.soundRemote, true)
        let olderWelcome = try JSONDecoder().decode(Welcome.self, from: Data(
            #"{"version":5,"hostName":"Mac","screenRecording":true,"accessibility":true}"#.utf8))
        XCTAssertNil(olderWelcome.soundRemote)
    }

    func testVolumeFromAClientIsMadeSafe() {
        XCTAssertEqual(SoundState.volume(0.3), 0.3)
        XCTAssertEqual(SoundState.volume(-2), 0)
        XCTAssertEqual(SoundState.volume(7), 1)
        XCTAssertNil(SoundState.volume(.nan))
        XCTAssertNil(SoundState.volume(.infinity))
    }

    func testMediaKeysAreTheKeyboardsOwn() {
        // NX_KEYTYPE_PLAY, NX_KEYTYPE_FAST, NX_KEYTYPE_REWIND, as F8, F9, F7 send them.
        XCTAssertEqual(MediaKey.playPause.eventData(down: true), 0x10_0A00)
        XCTAssertEqual(MediaKey.playPause.eventData(down: false), 0x10_0B00)
        XCTAssertEqual(MediaKey.next.eventData(down: true), 0x13_0A00)
        XCTAssertEqual(MediaKey.previous.eventData(down: false), 0x14_0B00)
        XCTAssertEqual(MediaKey.eventFlags(down: true), 0xA00)
        XCTAssertEqual(MediaKey.eventFlags(down: false), 0xB00)
        XCTAssertEqual(MediaKey.eventSubtype, 8)
    }
}

final class SoundAppsTests: XCTestCase {
    // 50 Paperboat Host, 51 its helper; 10 Safari and 11 its WebKit GPU
    // process; 20 Music; 30 Notification Center's daemon; 40 Mail (quiet).
    private let responsible: (Int32) -> Int32 = { [11: 10, 51: 50][$0] ?? $0 }
    private let info: (Int32) -> SoundAppInfo? = { pid in
        switch pid {
        case 10: return SoundAppInfo(name: "Safari", bundleID: "com.apple.Safari", shown: true)
        case 20: return SoundAppInfo(name: "Music", bundleID: "com.apple.Music", shown: true)
        case 30: return SoundAppInfo(name: "usernoted", bundleID: nil, shown: false)
        case 40: return SoundAppInfo(name: "Mail", bundleID: "com.apple.mail", shown: true)
        case 50: return SoundAppInfo(name: "Paperboat Host", bundleID: nil, shown: true)
        default: return nil
        }
    }

    private func process(_ pid: Int32, playing: Bool = true) -> SoundProcess {
        SoundProcess(object: UInt32(pid + 100), pid: pid, playing: playing)
    }

    func testHelpersCountForTheirAppAndEachAppIsListedOnce() {
        let processes = [process(11), process(10), process(20), process(40, playing: false)]
        let apps = SoundApps.playing(processes, own: 50, responsible: responsible, info: info)
        XCTAssertEqual(apps.map(\.name), ["Music", "Safari"])
        XCTAssertEqual(apps.map(\.pid), [20, 10])
    }

    func testOwnSoundAndBackgroundDaemonsAreLeftOut() {
        let processes = [process(50), process(51), process(30), process(99)]
        XCTAssertEqual(SoundApps.playing(processes, own: 50, responsible: responsible, info: info), [])
    }

    func testAnAppListenedToStaysListedWhileQuiet() {
        let processes = [process(20), process(40, playing: false)]
        let apps = SoundApps.playing(processes, own: 50, keep: [40], responsible: responsible, info: info)
        XCTAssertEqual(apps.map(\.name), ["Mail", "Music"])
        // One that quit is gone, kept or not.
        XCTAssertEqual(SoundApps.playing([], own: 50, keep: [77], responsible: responsible, info: info), [])
    }

    func testTheListIsSortedByNameAsPeopleRead() {
        let info: (Int32) -> SoundAppInfo? = { pid in
            SoundAppInfo(name: [1: "zoom", 2: "App 10", 3: "App 9", 4: "Arc"][pid] ?? "?", bundleID: nil, shown: true)
        }
        let processes = (1...4).map { SoundProcess(object: UInt32($0), pid: $0, playing: true) }
        let apps = SoundApps.playing(processes, own: 0, responsible: { $0 }, info: info)
        XCTAssertEqual(apps.map(\.name), ["App 9", "App 10", "Arc", "zoom"])
    }
}

final class SoundTapPlanTests: XCTestCase {
    private let responsible: (Int32) -> Int32 = { [11: 10, 12: 10, 51: 50][$0] ?? $0 }
    private let processes = [
        SoundProcess(object: 110, pid: 10, playing: false),
        SoundProcess(object: 111, pid: 11, playing: true),
        SoundProcess(object: 112, pid: 12, playing: false),
        SoundProcess(object: 120, pid: 20, playing: true),
        SoundProcess(object: 130, pid: 30, playing: false),
        SoundProcess(object: 150, pid: 50, playing: false),
        SoundProcess(object: 151, pid: 51, playing: true),
    ]

    func testAnAppIsTappedWithItsHelpers() {
        XCTAssertEqual(SoundTapPlan.make(app: 10, stage: [], processes: processes, own: 50, responsible: responsible),
                       .processes([110, 111, 112]))
    }

    func testTheStagesAppsComeAlongOnce() {
        // Safari listened to, Safari and Music on the stage: one capture, each once.
        XCTAssertEqual(SoundTapPlan.make(app: 10, stage: [10, 20], processes: processes, own: 50, responsible: responsible),
                       .processes([110, 111, 112, 120]))
    }

    func testAllOfTheMacsSoundLeavesOutOnlyPaperboatHost() {
        XCTAssertEqual(SoundTapPlan.make(app: nil, stage: [20], processes: processes, own: 50, responsible: responsible),
                       .allBut([150, 151]))
    }

    func testOwnProcessesAreNeverTapped() {
        XCTAssertEqual(SoundTapPlan.make(app: 50, stage: [], processes: processes, own: 50, responsible: responsible), .none)
    }

    func testAnAppWithoutAProcessWaits() {
        XCTAssertEqual(SoundTapPlan.make(app: 77, stage: [], processes: processes, own: 50, responsible: responsible), .none)
    }
}

final class TapFormatTests: XCTestCase {
    private func description(rate: Double = 48000, channels: UInt32 = 2, flags: AudioFormatFlags,
                             bits: UInt32 = 32, id: AudioFormatID = kAudioFormatLinearPCM) -> AudioStreamBasicDescription {
        let interleaved = flags & kAudioFormatFlagIsNonInterleaved == 0
        let bytes = bits / 8 * (interleaved ? channels : 1)
        return AudioStreamBasicDescription(mSampleRate: rate, mFormatID: id, mFormatFlags: flags, mBytesPerPacket: bytes,
                                           mFramesPerPacket: 1, mBytesPerFrame: bytes, mChannelsPerFrame: channels,
                                           mBitsPerChannel: bits, mReserved: 0)
    }

    private func int16s(_ data: Data) -> [Int16] {
        data.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }.map { Int16(littleEndian: $0) }
    }

    func testFloatFormatsAreTakenOthersNot() {
        let float = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked
        XCTAssertEqual(TapFormat(description(flags: float)), TapFormat(sampleRate: 48000, channels: 2, interleaved: true))
        XCTAssertEqual(TapFormat(description(rate: 44100, flags: float | kAudioFormatFlagIsNonInterleaved)),
                       TapFormat(sampleRate: 44100, channels: 2, interleaved: false))
        XCTAssertNil(TapFormat(description(flags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked, bits: 16)))
        XCTAssertNil(TapFormat(description(flags: float, id: kAudioFormatAppleLossless)))
        XCTAssertNil(TapFormat(description(rate: 0, flags: float)))
        XCTAssertNil(TapFormat(description(channels: 0, flags: float)))
    }

    func testInterleavedStereoBecomesTheClientsFormat() {
        let format = TapFormat(sampleRate: 48000, channels: 2, interleaved: true)
        let samples: [Float] = [0.5, -0.5, 1, -1]
        let data = samples.withUnsafeBufferPointer { format.s16(from: [$0]) }
        XCTAssertEqual(int16s(data ?? Data()), [16384, -16384, 32767, -32767])
    }

    func testTheTapsBuffersAreTheLastOnes() {
        // An aggregate device whose output also records: its input's buffer
        // comes first, the tap's two (one per channel) after it.
        let format = TapFormat(sampleRate: 48000, channels: 2, interleaved: false)
        let microphone: [Float] = [0.9, 0.9]
        let left: [Float] = [0.5, 0.25]
        let right: [Float] = [-0.5, -0.25]
        let data = microphone.withUnsafeBufferPointer { m in
            left.withUnsafeBufferPointer { l in
                right.withUnsafeBufferPointer { r in format.s16(from: [m, l, r]) }
            }
        }
        XCTAssertEqual(int16s(data ?? Data()), [16384, -16384, 8192, -8192])
    }

    func testTooFewOrEmptyBuffersAreNothing() {
        let format = TapFormat(sampleRate: 48000, channels: 2, interleaved: false)
        let one: [Float] = [0.5]
        XCTAssertNil(one.withUnsafeBufferPointer { format.s16(from: [$0]) })
        XCTAssertNil(TapFormat(sampleRate: 48000, channels: 2, interleaved: true).s16(from: []))
        XCTAssertNil(TapFormat(sampleRate: 48000, channels: 2, interleaved: true)
            .s16(from: [UnsafeBufferPointer(start: nil, count: 0)]))
    }
}

final class QuietCutoffTests: XCTestCase {
    func testSilenceIsSentForAMomentThenNotUntilSoundComesBack() {
        var cutoff = QuietCutoff(limit: 0.3)
        XCTAssertTrue(cutoff.send(silent: false, seconds: 0.01))
        // The first 0.3 s of silence still go: the end of the sound.
        XCTAssertTrue(cutoff.send(silent: true, seconds: 0.1))
        XCTAssertTrue(cutoff.send(silent: true, seconds: 0.15))
        XCTAssertFalse(cutoff.send(silent: true, seconds: 0.1))
        XCTAssertFalse(cutoff.send(silent: true, seconds: 5))
        XCTAssertTrue(cutoff.send(silent: false, seconds: 0.01))
        XCTAssertTrue(cutoff.send(silent: true, seconds: 0.1))
    }

    func testSilenceIsAllZeroSamples() {
        XCTAssertTrue(QuietCutoff.silent(Data(count: 8)))
        XCTAssertFalse(QuietCutoff.silent(Data([0, 0, 1, 0])))
    }
}
