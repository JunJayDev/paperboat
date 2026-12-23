import CoreAudioTypes
import Foundation

// The Mac's sound, from an iPhone or iPad: its volume, mute and output
// device, the keyboard's playback keys, and the apps playing there, any of
// which (or all of the Mac's sound) the device can listen to without a
// window. A capability each way (`Hello.soundRemote`, `Welcome.soundRemote`),
// no new protocol version.
//
// The types that travel, and the plain decisions both ends and the tests
// share; Core Audio itself stays in the host.

/// An output device the Mac can play to.
public struct SoundOutput: Codable, Equatable, Identifiable {
    /// Core Audio's unique ID for it: what `ClientMessage.soundOutput` names.
    public var id: String
    public var name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }
}

/// The Mac's sound output as it is now. Sent after `soundWatch(true)` and
/// whenever it changes on the Mac, whoever changed it.
public struct SoundState: Codable, Equatable {
    /// 0 to 1; nil when the output's volume cannot be set from the Mac
    /// (a display's speakers over HDMI, a digital output).
    public var volume: Double?
    /// Nil when the output cannot be muted.
    public var muted: Bool?
    /// The output in use, by `SoundOutput.id`.
    public var output: String?
    public var outputs: [SoundOutput]

    public init(volume: Double?, muted: Bool?, output: String?, outputs: [SoundOutput]) {
        self.volume = volume
        self.muted = muted
        self.output = output
        self.outputs = outputs
    }

    /// A volume a client asked for, made safe to set: within 0 to 1, nil
    /// for one that is not a number.
    public static func volume(_ asked: Double) -> Double? {
        asked.isFinite ? min(max(asked, 0), 1) : nil
    }
}

/// An app playing sound on the Mac.
public struct SoundApp: Codable, Equatable, Identifiable {
    public var pid: Int32
    public var name: String
    public var bundleID: String?
    /// Its icon, a PNG: with the first list that names the app to a client,
    /// left out after.
    public var icon: Data?

    public var id: Int32 { pid }

    public init(pid: Int32, name: String, bundleID: String? = nil, icon: Data? = nil) {
        self.pid = pid
        self.name = name
        self.bundleID = bundleID
        self.icon = icon
    }
}

/// What a device listens to without a window.
public struct SoundListen: Codable, Equatable {
    /// The app, by its pid; nil for all of the Mac's sound.
    public var app: Int32?
    /// The sound does not play on the Mac's own output while it is heard
    /// on the device.
    public var muteOnMac: Bool

    public init(app: Int32?, muteOnMac: Bool) {
        self.app = app
        self.muteOnMac = muteOnMac
    }
}

/// What the host sends without a window, as it has it: the answer to
/// `soundListen`, and again when that changes by itself (the app quit, the
/// permission came).
public struct SoundListening: Codable, Equatable {
    public enum Problem: String, Codable {
        /// macOS has not let Paperboat Host record the Mac's sound (System
        /// Settings › Privacy & Security › Screen & System Audio Recording),
        /// or is asking on the Mac now.
        case notAllowed
        /// The capture could not be set up.
        case failed
    }

    /// Nil: nothing.
    public var listen: SoundListen?
    public var problem: Problem?

    public init(listen: SoundListen? = nil, problem: Problem? = nil) {
        self.listen = listen
        self.problem = problem
    }
}

/// The keyboard's playback keys, which the Mac hands to whatever plays
/// (Music, Spotify, a browser) as it does for a keyboard's own.
public enum MediaKey: String, Codable, CaseIterable {
    case playPause, next, previous

    /// The key among macOS's system-defined key events (IOKit's
    /// `ev_keymap.h`): what Apple keyboards send for F8, F9 and F7
    /// (NX_KEYTYPE_PLAY, NX_KEYTYPE_FAST, NX_KEYTYPE_REWIND). A quick press
    /// of the last two goes to the next or previous track.
    public var systemCode: Int {
        switch self {
        case .playPause: return 16
        case .next: return 19
        case .previous: return 20
        }
    }

    /// The event's `data1`: the key in the upper 16 bits, then the key's
    /// state (0xA down, 0xB up).
    public func eventData(down: Bool) -> Int {
        (systemCode << 16) | ((down ? 0xA : 0xB) << 8)
    }

    /// The event's modifier flags field, which carries the same state.
    public static func eventFlags(down: Bool) -> UInt {
        down ? 0xA00 : 0xB00
    }

    /// NSEvent's subtype for these keys (NX_SUBTYPE_AUX_CONTROL_BUTTONS).
    public static let eventSubtype: Int16 = 8
}

/// What the playback keys act on: what the Mac's own Now Playing shows.
public struct NowPlaying: Codable, Equatable {
    /// Whether it plays now; nil when the Mac does not tell.
    public var playing: Bool?
    public var title: String?
    public var artist: String?

    public init(playing: Bool?, title: String? = nil, artist: String? = nil) {
        self.playing = playing
        self.title = title
        self.artist = artist
    }
}

// MARK: - Which apps play

/// A process the audio server knows, by its object and pid.
public struct SoundProcess: Equatable {
    public var object: UInt32
    public var pid: Int32
    public var playing: Bool

    public init(object: UInt32, pid: Int32, playing: Bool) {
        self.object = object
        self.pid = pid
        self.playing = playing
    }
}

/// What the Mac says about an app, for the list.
public struct SoundAppInfo: Equatable {
    public var name: String
    public var bundleID: String?
    /// An app a person would know: in the Dock or the menu bar, not a
    /// background daemon (whose sound counts for no app here).
    public var shown: Bool

    public init(name: String, bundleID: String?, shown: Bool) {
        self.name = name
        self.bundleID = bundleID
        self.shown = shown
    }
}

public enum SoundApps {
    /// The apps playing now, by name, each once. A helper process that
    /// plays (a browser's audio process, WebKit's GPU process) counts for
    /// the app responsible for it. `own` (Paperboat Host) and processes it
    /// is responsible for are left out. `keep`: apps listed even while
    /// quiet, those being listened to, as long as they run.
    public static func playing(_ processes: [SoundProcess], own: Int32, keep: Set<Int32> = [],
                               responsible: (Int32) -> Int32, info: (Int32) -> SoundAppInfo?) -> [SoundApp] {
        var pids = keep
        for process in processes where process.playing && process.pid != own {
            let owner = responsible(process.pid)
            guard owner != own else { continue }
            pids.insert(owner)
        }
        pids.remove(own)
        let apps = pids.compactMap { pid -> SoundApp? in
            guard let app = info(pid), app.shown || keep.contains(pid) else { return nil }
            return SoundApp(pid: pid, name: app.name, bundleID: app.bundleID)
        }
        return apps.sorted { a, b in
            let order = a.name.localizedStandardCompare(b.name)
            return order == .orderedSame ? a.pid < b.pid : order == .orderedAscending
        }
    }
}

// MARK: - Listening without a window

/// Which processes a capture of the Mac's sound takes in.
public enum SoundTapPlan: Equatable {
    /// Nothing to capture yet: the app plays through no process now.
    case none
    /// The sound of these processes (the audio server's process objects).
    case processes([UInt32])
    /// The sound of every process but these.
    case allBut([UInt32])

    /// For listening to `app` (nil: all of the Mac's sound), along with
    /// the apps whose windows are on the device's stage, whose sound the
    /// same capture then carries: a client plays one stream, so one
    /// capture sends everything it hears, and an app on the stage that is
    /// also listened to comes once. `own` is never taken in.
    public static func make(app: Int32?, stage: Set<Int32>, processes: [SoundProcess], own: Int32,
                            responsible: (Int32) -> Int32) -> SoundTapPlan {
        let mine = processes.filter { $0.pid == own || responsible($0.pid) == own }.map(\.object)
        guard let app else { return .allBut(Set(mine).sorted()) }
        let wanted = stage.union([app]).subtracting([own])
        let objects = processes.filter { process in
            process.pid != own && (wanted.contains(process.pid) || wanted.contains(responsible(process.pid)))
        }.map(\.object)
        return objects.isEmpty ? .none : .processes(Set(objects).sorted())
    }
}

/// The format a capture delivers, as Core Audio describes it: only 32-bit
/// float linear PCM is taken, interleaved or one buffer per channel.
public struct TapFormat: Equatable {
    public var sampleRate: Double
    public var channels: Int
    public var interleaved: Bool

    public init(sampleRate: Double, channels: Int, interleaved: Bool) {
        self.sampleRate = sampleRate
        self.channels = channels
        self.interleaved = interleaved
    }

    public init?(_ description: AudioStreamBasicDescription) {
        guard description.mFormatID == kAudioFormatLinearPCM,
              description.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              description.mBitsPerChannel == 32,
              description.mChannelsPerFrame > 0, description.mChannelsPerFrame <= 8,
              description.mSampleRate >= 8000, description.mSampleRate <= 192_000 else { return nil }
        self.init(sampleRate: description.mSampleRate, channels: Int(description.mChannelsPerFrame),
                  interleaved: description.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0)
    }

    /// The capture's samples, as the 16-bit interleaved samples the client
    /// plays (`AudioFrameHeader`, `.pcm16`), at the capture's own rate. An
    /// aggregate device hands over its own inputs' buffers before the
    /// capture's, so the capture's are the last ones. Nil when there are
    /// too few, or none.
    public func s16(from buffers: [UnsafeBufferPointer<Float>]) -> Data? {
        let wanted = interleaved ? 1 : channels
        guard buffers.count >= wanted else { return nil }
        let taken = Array(buffers.suffix(wanted))
        guard taken.allSatisfy({ $0.baseAddress != nil && !$0.isEmpty }) else { return nil }
        return PCM.s16(from: taken, channels: channels)
    }
}

/// Sends a capture's sound until it has been pure silence for `limit`
/// seconds, and again as soon as there is sound: a capture delivers silence
/// as readily as sound, which would cost the link 1.5 Mbit/s for nothing.
public struct QuietCutoff: Equatable {
    public let limit: Double
    private var silence = 0.0

    public init(limit: Double = 0.3) {
        self.limit = limit
    }

    /// Whether to send a piece `seconds` long.
    public mutating func send(silent: Bool, seconds: Double) -> Bool {
        guard silent else {
            silence = 0
            return true
        }
        silence += seconds
        return silence <= limit
    }

    /// Whether 16-bit samples are all zero.
    public static func silent(_ samples: Data) -> Bool {
        samples.allSatisfy { $0 == 0 }
    }
}
