import CoreGraphics
import Foundation

// Coordinates. "Stage points" are points on the host's stage display, origin
// at its top-left corner, y growing downward. The stage is a virtual display
// the host creates for the session; every window being ferried lives on it.

public struct StageRect: Codable, Equatable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public init(_ rect: CGRect) {
        self.init(x: rect.minX, y: rect.minY, width: rect.width, height: rect.height)
    }

    public var cgRect: CGRect { CGRect(x: x, y: y, width: width, height: height) }
}

// MARK: - Client → host

/// The local screen the remote windows will appear on.
public struct ScreenInfo: Codable, Equatable {
    /// Size, in points, of the area of the screen that windows may occupy.
    /// The stage's usable area is made exactly this size, so a remote window
    /// that fills the stage fills the local screen.
    public var visibleWidth: Double
    public var visibleHeight: Double
    public var scale: Double
    public var refreshRate: Double

    public init(visibleWidth: Double, visibleHeight: Double, scale: Double, refreshRate: Double) {
        self.visibleWidth = visibleWidth
        self.visibleHeight = visibleHeight
        self.scale = scale
        self.refreshRate = refreshRate
    }
}

public struct Hello: Codable {
    public var version: Int
    public var clientName: String
    /// The client's interface language ("zh", "en"), for the notices the
    /// host words for it. Absent from older clients: the host's own then.
    public var language: String?
    /// True when the client pulls the windows the host hands over
    /// (`HostMessage.handOver`). Not a new protocol version, which would
    /// lock this client out of every older host: a client without it is
    /// simply never sent one.
    public var handOver: Bool?
    /// The UUIDs of the client's displays, for the host to find in Universal
    /// Control's arrangement which of them meets which of its own. Sent
    /// along with `handOver`.
    public var displays: [String]?
    /// Limits on the pictures, chosen for this host. A host whose `Welcome`
    /// says `videoLimits` keeps to them and takes later changes as
    /// `ClientMessage.videoLimits`; an older one ignores them.
    public var video: VideoLimits?
    /// The client's own id: the identity it pairs under. With `proof`, the
    /// host can tell which device a connection is, so that the same device
    /// coming back replaces its own earlier connection and nobody else's.
    public var device: String?
    /// The client's key applied to a secret both ends of this one TLS
    /// connection export (`DeviceProof`): which of the host's keys the
    /// connection was made with. Filled in by `RemoteSession` once the
    /// connection is up.
    public var proof: String?
    /// True when the client understands `HostMessage.windowTaken` and
    /// `WindowInfo.elsewhere`: a host serving several devices at once tells
    /// it so instead of with a notice.
    public var multiDevice: Bool?
    /// True when the client takes files from the host: `copiedFiles`,
    /// `sendingFiles`, `sendingFailed` and `.file` frames toward it.
    public var hostFiles: Bool?

    // What the remote and files pages need, a capability each (set after init).
    // MARK: Sound remote (sound)
    /// True when the client takes the Mac's sound remote: `soundState`,
    /// `soundApps` and `soundListening`, and sound frames without a stage.
    public var soundRemote: Bool?

    // MARK: Screen remote (screen)
    /// True when the client takes `screenState` and sends the screen
    /// remote's messages (`screenStatus` and the rest) to a host whose
    /// `Welcome.screenRemote` is true.
    public var screenRemote: Bool?

    // MARK: Mac tools (tools)
    /// True when the client takes the Remote tab's tools (`HostMessage.tools`):
    /// the Mac's status, its running apps, links, and how to wake it.
    public var tools: Bool?

    // MARK: Folders (folders)
    /// True when the client takes `HostMessage.folders` and the `.file`
    /// frames of `FolderRequest.read`.
    public var folders: Bool?

    // MARK: Streaming
    /// How the client can play sound besides `pcm16`: raw values of
    /// `AudioFrameHeader.Codec`. A host sends any other codec only to a
    /// client that names it here.
    public var soundCodecs: [UInt8]?

    public init(version: Int, clientName: String, language: String? = Language.code, handOver: Bool? = nil,
                displays: [String]? = nil, video: VideoLimits? = nil, device: String? = nil,
                multiDevice: Bool? = nil, hostFiles: Bool? = nil) {
        self.version = version
        self.clientName = clientName
        self.language = language
        self.handOver = handOver
        self.displays = displays
        self.video = video
        self.device = device
        self.multiDevice = multiDevice
        self.hostFiles = hostFiles
    }
}

/// How far the pictures may go, as remote desktop apps let one cap them: a
/// slower frame rate or a lower bit rate spares a metered or shared link.
/// Below the caps the host still follows what the link carries.
public struct VideoLimits: Codable, Equatable {
    /// Pictures a second at most; nil: as many as the stage refreshes.
    public var frameRate: Int?
    /// Bits per second at most; nil: as many as the link carries.
    public var bitrate: Int?

    public init(frameRate: Int? = nil, bitrate: Int? = nil) {
        self.frameRate = frameRate
        self.bitrate = bitrate
    }
}

public enum MouseKind: String, Codable {
    case move, down, up, drag
}

public struct MouseEvent: Codable {
    public var kind: MouseKind
    /// 0 left, 1 right, 2 and up: other buttons.
    public var button: Int
    public var x: Double
    public var y: Double
    public var clickCount: Int
    /// `CGEventFlags` raw value.
    public var flags: UInt64
    public var dx: Double
    public var dy: Double
    public var pressure: Double
    /// Client `uptime()`.
    public var time: Double

    public init(kind: MouseKind, button: Int, x: Double, y: Double, clickCount: Int, flags: UInt64,
                dx: Double, dy: Double, pressure: Double, time: Double) {
        self.kind = kind
        self.button = button
        self.x = x
        self.y = y
        self.clickCount = clickCount
        self.flags = flags
        self.dx = dx
        self.dy = dy
        self.pressure = pressure
        self.time = time
    }
}

/// A scroll or trackpad gesture event, carried as the system's own serialized
/// form so that phases, momentum and gesture values arrive untouched.
public struct RawEvent: Codable {
    public var data: Data
    public var x: Double
    public var y: Double
    public var time: Double

    public init(data: Data, x: Double, y: Double, time: Double) {
        self.data = data
        self.x = x
        self.y = y
        self.time = time
    }
}

/// Scrolling by fingers on glass, where there is no system event to pass
/// along: only how far, and where in the gesture this step falls. The host
/// builds the event its apps expect.
public struct ScrollEvent: Codable, Equatable {
    public enum Phase: String, Codable {
        /// Fingers down and moving.
        case began, changed, ended, cancelled
        /// Fingers lifted; the content coasts on.
        case momentumBegan, momentum, momentumEnded
    }

    public var phase: Phase
    /// How far the content moves, in stage points: positive `dy` moves it
    /// down the screen (showing what was above), positive `dx` to the right.
    public var dx: Double
    public var dy: Double
    /// The stage point under the fingers.
    public var x: Double
    public var y: Double
    /// `CGEventFlags` raw value.
    public var flags: UInt64
    /// Client `uptime()`.
    public var time: Double

    public init(phase: Phase, dx: Double, dy: Double, x: Double, y: Double, flags: UInt64 = 0, time: Double) {
        self.phase = phase
        self.dx = dx
        self.dy = dy
        self.x = x
        self.y = y
        self.flags = flags
        self.time = time
    }
}

/// A pinch meant for the remote app, as a trackpad would report it.
public struct MagnifyEvent: Codable, Equatable {
    public enum Phase: String, Codable { case began, changed, ended }

    public var phase: Phase
    /// The change since the last step: 0.1 is ten percent larger.
    public var magnification: Double
    public var x: Double
    public var y: Double
    public var time: Double

    public init(phase: Phase, magnification: Double, x: Double, y: Double, time: Double) {
        self.phase = phase
        self.magnification = magnification
        self.x = x
        self.y = y
        self.time = time
    }
}

/// A touch that means "click here", from a finger, which is far less exact
/// than a pointer. The host may land the click on the control next to the
/// point when the point itself is on nothing that takes a click.
public struct TapEvent: Codable, Equatable {
    public var x: Double
    public var y: Double
    /// 0 left, 1 right.
    public var button: Int
    /// 1 for a single tap, 2 for the second tap of a double tap.
    public var clickCount: Int
    /// How far from the point a control may be and still get the click, in
    /// stage points. 0: exactly where the finger was.
    public var reach: Double
    public var flags: UInt64
    public var time: Double

    public init(x: Double, y: Double, button: Int, clickCount: Int, reach: Double, flags: UInt64 = 0,
                time: Double) {
        self.x = x
        self.y = y
        self.button = button
        self.clickCount = clickCount
        self.reach = reach
        self.flags = flags
        self.time = time
    }
}

public struct KeyEvent: Codable {
    public var keyCode: UInt16
    public var down: Bool
    /// True for a modifier key going down or up.
    public var modifier: Bool
    public var flags: UInt64
    public var isRepeat: Bool
    public var keyboardType: Int
    public var time: Double

    public init(keyCode: UInt16, down: Bool, modifier: Bool, flags: UInt64, isRepeat: Bool,
                keyboardType: Int, time: Double) {
        self.keyCode = keyCode
        self.down = down
        self.modifier = modifier
        self.flags = flags
        self.isRepeat = isRepeat
        self.keyboardType = keyboardType
        self.time = time
    }
}

public struct ClipboardContent: Codable, Equatable {
    /// Pasteboard type identifier → bytes.
    public var items: [String: Data]
    public init(items: [String: Data]) { self.items = items }
}

public enum ClientMessage: Codable {
    case hello(Hello)
    case listWindows
    /// Move a window onto the stage and start showing it locally. With
    /// `focus`, also bring it forward and give it the host's keyboard. The
    /// stage is created for `screen` if there is none yet. With `frame`, the
    /// window is given that rectangle of the stage (stage points) instead of
    /// keeping its size in the middle: a phone asks for its own shape.
    case pull(windowID: UInt32, focus: Bool, screen: ScreenInfo, frame: StageRect? = nil)
    /// Give a window on the stage another rectangle (stage points): the
    /// client's room for it changed (rotation, keyboard, zoom). The host
    /// answers with `placed`.
    case place(windowID: UInt32, frame: StageRect)
    /// Put a window back where it was before `pull`.
    case release(windowID: UInt32)
    /// Make a ferried window the one that receives keys on the host.
    case focus(windowID: UInt32)
    case mouse(MouseEvent)
    case raw(RawEvent)
    case key(KeyEvent)
    case scroll(ScrollEvent)
    case magnify(MagnifyEvent)
    case tap(TapEvent)
    /// Text to type as it is, whatever keyboard or input method the host has
    /// selected: what an on-screen keyboard or its input method produced.
    case text(String)
    case clipboard(ClipboardContent)
    case inputSource(id: String)
    /// Ask for the menu bar of the app whose window is in front on the stage.
    case requestMenus
    /// Choose a menu item. `path` holds the index at each level; `titles` the
    /// titles along the way, so a menu that changed in the meantime cannot
    /// cause a different item to be chosen.
    case chooseMenu(pid: Int32, path: [Int], titles: [String])
    case requestKeyframe
    /// How long pictures took from capture to the client's screen lately, in
    /// seconds. The host slows down when that grows.
    case videoDelay(seconds: Double)
    /// How many bytes of `.video` frames (their payloads) have arrived on
    /// this connection since it was made, sent shortly after some have. Only
    /// to a host whose `Welcome.videoReceipts` is true: what it has sent
    /// beyond this is still on its way.
    case videoReceived(bytes: Int)
    /// Whether to send the sound of the apps that have windows on the stage.
    case audio(enabled: Bool)
    /// Ask for a small picture of each window in the list, at most `maxSide`
    /// pixels on its longer side. They arrive one by one as `preview`.
    case requestPreviews(maxSide: Int)
    /// Ask for an app's icon, `side` pixels square: larger than the ones
    /// that come with the window list, for this Mac's Dock. Only for a host
    /// whose `Welcome` says `appIcons`. It arrives as `appIcon`.
    case requestAppIcon(pid: Int32, side: Int)
    /// Ask to be told the shape of the host's desktop, now and whenever it
    /// changes. Only for a host whose `Welcome` says `desktop`. It arrives
    /// as `desktop`.
    case watchDesktop
    /// Ask for the apps the host could open, running or not. Only for a
    /// host whose `Welcome` says `apps`. They arrive as `appList`.
    case listApps
    /// Ask for the icons of some of those apps, `side` pixels square. They
    /// arrive one by one as `launchIcon`.
    case requestLaunchIcons(paths: [String], side: Int)
    /// Open one of those apps, as a click on its icon in the host's Dock
    /// does: start it, or have a running one open a window. The host
    /// answers with `appOpened` and the window to fetch.
    case openApp(path: String)
    /// New limits on the pictures. Only for a host whose `Welcome` says
    /// `videoLimits`.
    case videoLimits(VideoLimits)
    /// Files let go on a window; their bytes follow in `.file` frames. Only
    /// for a host whose `Welcome` says `files`.
    case dropFiles(FileDrop)
    /// Send the files of this `copiedFiles`: the host answers with
    /// `sendingFiles`, the files' bytes in `.file` frames, or `sendingFailed`.
    /// Only to a host whose `Welcome.sendsFiles` is true.
    case fetchCopiedFiles(id: UInt32)
    case ping(id: UInt32, clientTime: Double)
    /// The pointer left or came onto this Mac at a left or right edge, for
    /// the host to learn which side this Mac is on. Sent only to a host
    /// whose `Welcome.handOver` is true.
    case crossing(PointerCrossing)

    // The remote and files pages. Sent only to a host whose Welcome says it takes them.
    // MARK: Sound remote (sound)
    /// Be told the Mac's sound output (`soundState`) and the apps playing
    /// (`soundApps`), now and on every change; false stops.
    case soundWatch(Bool)
    /// Set the Mac's output volume, 0 to 1.
    case soundVolume(Double)
    case soundMute(Bool)
    /// Play to this output device (`SoundOutput.id`).
    case soundOutput(String)
    /// Press one of the keyboard's playback keys on the Mac.
    case soundKey(MediaKey)
    /// Send this app's sound, or all of the Mac's, in sound frames as the
    /// stage's is sent, without a window; nil stops. Answered with
    /// `soundListening`.
    case soundListen(SoundListen?)
    /// Ask what the Mac plays, and whether it does now. Only to a host whose
    /// `Welcome.nowPlaying` is true, which answers it with
    /// `HostMessage.nowPlaying`.
    case nowPlaying

    // MARK: Screen remote (screen)
    /// Ask how the Mac's screen is: its displays' brightness and Keep
    /// Awake. Answered with `screenState`, as every case below is.
    case screenStatus
    /// Set a display's brightness, 0 to 1.
    case screenBrightness(display: UInt32, level: Double)
    /// A display one step brighter or darker, as a brightness key makes it:
    /// for one whose level the host cannot read (`ScreenDisplay.brightness`
    /// nil).
    case screenBrightnessStep(display: UInt32, up: Bool)
    /// Turn the displays off, lock the screen, or put the Mac to sleep.
    case screenAction(ScreenAction)
    /// Keep the Mac and its display awake for `seconds` (nil: until turned
    /// off; see `KeepAwake.accepts`), or with `on` false no longer.
    case screenKeepAwake(on: Bool, seconds: Double?)
    /// Take a picture of the Mac's displays. It comes as files, as copied
    /// files do: `sendingFiles` with this id and `.file` frames, or
    /// `sendingFailed`.
    case screenshot(id: UInt32)
    /// Take a small picture of (a part of) a window or the Mac's display. Only to a host
    /// whose `Welcome.screenPictures` is true, which answers it with
    /// `HostMessage.screenPicture`.
    case screenPicture(ScreenPictureRequest)

    // MARK: Mac tools (tools)
    /// The Remote tab's tools: the Mac's status, its running apps, a link
    /// to open. Only to a host whose `Welcome.tools` is true.
    case tools(MacToolsRequest)

    // MARK: Folders (folders)
    /// The Mac's folders (`Folders.swift`). Only to a host whose
    /// `Welcome.folders` is true.
    case folders(FolderRequest)

    // MARK: Entire Screen (entire-screen)
    /// Show one of the Mac's own displays live, or another one of them, or
    /// (nil) stop (`EntireScreen.swift`). Only to a host whose
    /// `Welcome.entireScreen` is true, which answers with
    /// `HostMessage.entireScreen` and then sends pictures of the display.
    case entireScreen(EntireScreenRequest?)
}

// MARK: - Host → client

public struct Welcome: Codable {
    public var version: Int
    public var hostName: String
    public var screenRecording: Bool
    public var accessibility: Bool
    /// The host's name on the Tailscale network, when Tailscale is running
    /// there. A phone that learns it at home can come back from anywhere
    /// without anyone typing an address.
    public var tailscaleAddress: String?
    /// True when the host answers `requestAppIcon`. Not a new protocol
    /// version: a host without it says nothing, and is not asked.
    public var appIcons: Bool?
    /// True when the host answers `watchDesktop`.
    public var desktop: Bool?
    /// True when the host hands windows over and learns from `crossing`
    /// which side the client is on.
    public var handOver: Bool?
    /// True when the host lists the apps it could open and opens them
    /// (`listApps`, `openApp`).
    public var apps: Bool?
    /// True when the host keeps to `Hello.video` and takes
    /// `ClientMessage.videoLimits`.
    public var videoLimits: Bool?
    /// True when the host takes `dropFiles` and `.file` frames.
    public var files: Bool?
    /// True when the host serves several devices at once: another device
    /// may take one of this client's windows (`windowTaken`), and the window
    /// list says which windows are on another device (`WindowInfo.elsewhere`).
    public var multiDevice: Bool?
    /// True when the host tells a client whose `Hello.hostFiles` is true of
    /// the files copied there (`copiedFiles`), sends them when asked
    /// (`fetchCopiedFiles`), and takes files only to be saved
    /// (`FileDrop.saveOnly`).
    public var sendsFiles: Bool?

    // What the remote and files pages need, a capability each (set after init).
    // MARK: Sound remote (sound)
    /// True when the host takes `soundWatch`, `soundVolume`, `soundMute`,
    /// `soundOutput`, `soundKey` and `soundListen`.
    public var soundRemote: Bool?
    /// True when the host answers `ClientMessage.nowPlaying`.
    public var nowPlaying: Bool?

    // MARK: Screen remote (screen)
    /// True when the host answers the screen remote's messages
    /// (`screenStatus` and the rest) from a client whose
    /// `Hello.screenRemote` is true, and posts that client's slide keys
    /// (`SlideKey`) while it has no stage.
    public var screenRemote: Bool?
    /// True when the host answers `ClientMessage.screenPicture`.
    public var screenPictures: Bool?

    // MARK: Mac tools (tools)
    /// True when the host answers `ClientMessage.tools`. Sent only to a
    /// client whose `Hello.tools` is true, with `wake`.
    public var tools: Bool?
    /// The host's network interfaces, for the client to wake it from sleep
    /// later (`WakeOnLAN`).
    public var wake: [WakeTarget]?

    // MARK: Folders (folders)
    /// True when the host serves its folders: `ClientMessage.folders`.
    public var folders: Bool?

    // MARK: Entire Screen (entire-screen)
    /// True when the host shows its own displays live and takes input for
    /// them: `ClientMessage.entireScreen`.
    public var entireScreen: Bool?

    // MARK: Streaming
    /// True when the host takes `ClientMessage.videoReceived`.
    public var videoReceipts: Bool?

    public init(version: Int, hostName: String, screenRecording: Bool, accessibility: Bool,
                tailscaleAddress: String? = nil, appIcons: Bool? = nil, desktop: Bool? = nil, handOver: Bool? = nil,
                apps: Bool? = nil, videoLimits: Bool? = nil, files: Bool? = nil, multiDevice: Bool? = nil,
                sendsFiles: Bool? = nil) {
        self.version = version
        self.hostName = hostName
        self.screenRecording = screenRecording
        self.accessibility = accessibility
        self.tailscaleAddress = tailscaleAddress
        self.appIcons = appIcons
        self.desktop = desktop
        self.handOver = handOver
        self.apps = apps
        self.videoLimits = videoLimits
        self.files = files
        self.multiDevice = multiDevice
        self.sendsFiles = sendsFiles
    }
}

/// The stage the host has just created. It exists only while windows are
/// being ferried: the first pull creates it, and it goes away shortly after
/// the last window has left it.
public struct StageInfo: Codable, Equatable {
    /// Full size of the stage display in points.
    public var width: Double
    public var height: Double
    /// The part of the stage windows may occupy (below its menu bar).
    public var visible: StageRect
    public var scale: Double

    public init(width: Double, height: Double, visible: StageRect, scale: Double) {
        self.width = width
        self.height = height
        self.visible = visible
        self.scale = scale
    }
}

/// A window on the host the user could paperboat over.
public struct WindowInfo: Codable, Identifiable, Equatable {
    public var id: UInt32
    public var pid: Int32
    public var app: String
    public var bundleID: String?
    public var title: String
    public var width: Double
    public var height: Double
    /// On this client's own stage.
    public var onStage: Bool
    public var minimized: Bool
    /// The name of another device that has the window now, from a host
    /// that serves several at once. Fetching it takes it from there.
    public var elsewhere: String?
    /// How many windows lie in front of it on the Mac: 0 for the front one.
    /// Nil for one not on screen, and from a host that does not say.
    public var depth: Int?

    public init(id: UInt32, pid: Int32, app: String, bundleID: String?, title: String,
                width: Double, height: Double, onStage: Bool, minimized: Bool, elsewhere: String? = nil, depth: Int? = nil) {
        self.id = id
        self.pid = pid
        self.app = app
        self.bundleID = bundleID
        self.title = title
        self.width = width
        self.height = height
        self.onStage = onStage
        self.minimized = minimized
        self.elsewhere = elsewhere
        self.depth = depth
    }
}

/// Another device fetched one of this client's windows: the window has
/// left this client's stage for that device's.
public struct WindowTaken: Codable, Equatable {
    public var windowID: UInt32
    /// The other device's name, as it says in its hello.
    public var by: String
    /// The window's title, for saying which window went.
    public var title: String

    public init(windowID: UInt32, by: String, title: String) {
        self.windowID = windowID
        self.by = by
        self.title = title
    }
}

/// An app on the host the user could open from here: one in the host's
/// Applications folders, running or not.
public struct LaunchableApp: Codable, Identifiable, Equatable {
    /// Where its bundle is on the host: what `openApp` names.
    public var path: String
    /// Its name as the host's Finder shows it.
    public var name: String
    public var bundleID: String?

    public var id: String { path }

    public init(path: String, name: String, bundleID: String?) {
        self.path = path
        self.name = name
        self.bundleID = bundleID
    }

    /// Whether a search for `text` finds it: by the name the host shows
    /// (which may be in the host's language) or by its bundle's file name.
    public func matches(_ text: String) -> Bool {
        let file = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
        return name.localizedStandardContains(text) || file.localizedStandardContains(text)
    }
}

public struct LaunchIcon: Codable {
    public var path: String
    public var png: Data

    public init(path: String, png: Data) {
        self.path = path
        self.png = png
    }
}

/// What came of `openApp`.
public struct AppOpened: Codable, Equatable {
    public var path: String
    /// The window to fetch: the one the app opened, or the front one it
    /// already had. Nil when it showed none in time, or was not opened.
    public var windowID: UInt32?
    /// Why the host could not open it, in the host's words.
    public var failure: String?

    public init(path: String, windowID: UInt32?, failure: String? = nil) {
        self.path = path
        self.windowID = windowID
        self.failure = failure
    }
}

/// A small picture of a window, for a list that shows what each window
/// looks like.
public struct WindowPreview: Codable {
    public var windowID: UInt32
    public var jpeg: Data
    /// Size of the picture in pixels.
    public var width: Int
    public var height: Int

    public init(windowID: UInt32, jpeg: Data, width: Int, height: Int) {
        self.windowID = windowID
        self.jpeg = jpeg
        self.width = width
        self.height = height
    }
}

/// The host's desktop as other programs on the host see it: the box around
/// all its displays, and the box around its own ones, without the displays
/// Paperboat adds (the stage, a decoy). In the host's global coordinates.
///
/// A program that shares one mouse between computers (Deskflow, Synergy,
/// Barrier) takes the whole box for the host's screen and places the edges
/// where the pointer crosses over by percentages of it. While a stage
/// exists the host's own screen is only a part of that box, a different
/// part for every size of stage; these numbers say which.
public struct HostDesktop: Codable, Equatable {
    public var box: StageRect
    public var own: StageRect

    public init(box: StageRect, own: StageRect) {
        self.box = box
        self.own = own
    }

    /// The host's desktop once Paperboat's displays are gone.
    public var withoutPaperboat: HostDesktop { HostDesktop(box: own, own: own) }

    /// The part of the box's top (and bottom) edge that the host's own
    /// displays span, in percent of the edge.
    public var acrossPercent: ClosedRange<Double> { Self.percent(own.x, own.width, of: box.x, box.width) }
    /// The same for the left (and right) edge, from the top.
    public var downPercent: ClosedRange<Double> { Self.percent(own.y, own.height, of: box.y, box.height) }

    private static func percent(_ start: Double, _ length: Double, of origin: Double, _ whole: Double) -> ClosedRange<Double> {
        guard whole > 0 else { return 0...100 }
        func rounded(_ value: Double) -> Double { (min(max(value, 0), 100) * 100).rounded() / 100 }
        let from = rounded((start - origin) / whole * 100)
        return from...max(from, rounded((start + length - origin) / whole * 100))
    }
}

public struct AppIcon: Codable {
    public var pid: Int32
    public var png: Data
    public init(pid: Int32, png: Data) {
        self.pid = pid
        self.png = png
    }
}

/// One window currently visible on the stage.
public struct StageWindow: Codable, Equatable {
    public var id: UInt32
    public var pid: Int32
    /// Window server level: 0 for ordinary windows, higher for menus, panels
    /// and other things that float above them.
    public var layer: Int
    public var frame: StageRect
    public var title: String
    public var app: String
    /// True for a window the client fetched, as opposed to one that its app
    /// opened on the stage by itself (a dialog, a menu, a second window).
    public var pulled: Bool?
    /// Where a fetched window's close button is, measured from the window's
    /// top-left corner. The client can give a click there another meaning.
    public var closeButton: StageRect?
    /// Set on the small window that macOS 27 lays over the three title bar
    /// buttons of a window whose display is being captured: the ID of the
    /// window underneath. In the picture it is a grey capsule with a
    /// "being shared" sign where the red, yellow and green buttons were. A
    /// client shows no window of its own for it: it is part of the picture
    /// of the window underneath.
    public var controlsOf: UInt32?

    public init(id: UInt32, pid: Int32, layer: Int, frame: StageRect, title: String, app: String,
                pulled: Bool? = nil, closeButton: StageRect? = nil, controlsOf: UInt32? = nil) {
        self.id = id
        self.pid = pid
        self.layer = layer
        self.frame = frame
        self.title = title
        self.app = app
        self.pulled = pulled
        self.closeButton = closeButton
        self.controlsOf = controlsOf
    }
}

/// Finds the windows that hold another window's title bar buttons.
public enum TitleBarControls {
    /// Nothing larger than this is taken for a set of three buttons.
    static let largest = CGSize(width: 120, height: 40)
    /// How far from the window's top-left corner the buttons can begin.
    static let reach = 60.0

    /// Marks, in a layout given front to back, each small window that lies
    /// over the top-left corner of a larger window of the same app right
    /// behind it.
    public static func mark(_ windows: inout [StageWindow]) {
        for index in windows.indices {
            let small = windows[index]
            guard small.layer == 0, small.pulled != true,
                  small.frame.width <= largest.width, small.frame.height <= largest.height else { continue }
            let owner = windows[(index + 1)...].first { candidate in
                candidate.pid == small.pid && candidate.layer == 0
                    && (candidate.frame.width > largest.width || candidate.frame.height > largest.height)
                    && candidate.frame.cgRect.contains(small.frame.cgRect)
            }
            guard let owner, small.frame.x - owner.frame.x <= reach, small.frame.y - owner.frame.y <= reach else { continue }
            windows[index].controlsOf = owner.id
        }
    }
}

/// Finds the ordinary window a floating one (a menu, a tooltip, the bar of an
/// input method's candidates) belongs to.
public enum FloatingOwner {
    /// `ordinary`: the windows at level 0, front to back. The front one of
    /// the same app that the floating window lies over; else the front one
    /// of that app; else the front one it lies over; else the front one.
    public static func find(for floating: StageWindow, among ordinary: [StageWindow]) -> StageWindow? {
        let own = ordinary.filter { $0.pid == floating.pid }
        func under(_ windows: [StageWindow]) -> StageWindow? {
            windows.first { $0.frame.cgRect.intersects(floating.frame.cgRect) }
        }
        return under(own) ?? own.first ?? under(ordinary) ?? ordinary.first
    }
}

/// Where every stage window is, front to back, at the moment a picture was
/// captured. The client cuts each window out of that picture.
public struct Geometry: Codable, Equatable {
    /// The picture this layout belongs to: apply it together with the video
    /// frame carrying this sequence number.
    public var frameSeq: UInt32
    public var windows: [StageWindow]
    /// Windows that were brought over and have since been minimized on the
    /// host. They are not on the stage, but they are not gone either.
    public var minimized: [UInt32]

    public init(frameSeq: UInt32, windows: [StageWindow], minimized: [UInt32]) {
        self.frameSeq = frameSeq
        self.windows = windows
        self.minimized = minimized
    }
}

/// What is on the stage, without reference to a picture.
public struct StageLayout: Equatable {
    public var windows: [StageWindow]
    public var minimized: [UInt32]

    public init(windows: [StageWindow], minimized: [UInt32]) {
        self.windows = windows
        self.minimized = minimized
    }
}

public struct CursorShape: Codable {
    public var id: UInt32
    public var png: Data
    /// Size in points.
    public var width: Double
    public var height: Double
    public var hotX: Double
    public var hotY: Double

    public init(id: UInt32, png: Data, width: Double, height: Double, hotX: Double, hotY: Double) {
        self.id = id
        self.png = png
        self.width = width
        self.height = height
        self.hotX = hotX
        self.hotY = hotY
    }
}

/// One entry of a remote app's menu bar or of one of its menus.
public struct MenuEntry: Codable, Equatable {
    public var title: String
    public var enabled: Bool
    /// The check mark or other mark shown beside the title, if any.
    public var mark: String?
    /// Keyboard shortcut: the key, and which modifiers go with it
    /// (`NSEvent.ModifierFlags` raw value).
    public var key: String?
    public var modifiers: UInt
    public var separator: Bool
    /// Nil for an ordinary item; the submenu's entries otherwise.
    public var children: [MenuEntry]?

    public init(title: String, enabled: Bool, mark: String?, key: String?, modifiers: UInt,
                separator: Bool, children: [MenuEntry]?) {
        self.title = title
        self.enabled = enabled
        self.mark = mark
        self.key = key
        self.modifiers = modifiers
        self.separator = separator
        self.children = children
    }
}

/// The menu bar of one app on the host, without the Apple menu.
public struct MenuBar: Codable, Equatable {
    public var pid: Int32
    public var app: String
    public var menus: [MenuEntry]

    public init(pid: Int32, app: String, menus: [MenuEntry]) {
        self.pid = pid
        self.app = app
        self.menus = menus
    }
}

/// The outline of a window, in one of two forms.
///
/// For an ordinary window, how opaque it is around its four corners:
/// `alpha` is a square of `side` x `side` bytes, one per pixel, 0 transparent
/// to 255 opaque. Its four quadrants are the window's four corners; the row
/// and column through the middle stand for the straight edges and stretch to
/// whatever size the window has. This form stays right while the window is
/// resized.
///
/// For a window that is not a rounded rectangle (a menu, whose window is much
/// larger than what it shows; a popover with its arrow), how opaque every
/// pixel is: `mask` holds `maskWidth` x `maskHeight` bytes, zlib-compressed.
public struct WindowShape: Codable, Equatable {
    public var windowID: UInt32
    public var side: Int
    public var scale: Double
    public var alpha: Data
    public var maskWidth: Int?
    public var maskHeight: Int?
    public var mask: Data?

    public init(windowID: UInt32, side: Int, scale: Double, alpha: Data,
                maskWidth: Int? = nil, maskHeight: Int? = nil, mask: Data? = nil) {
        self.windowID = windowID
        self.side = side
        self.scale = scale
        self.alpha = alpha
        self.maskWidth = maskWidth
        self.maskHeight = maskHeight
        self.mask = mask
    }
}

/// The host's virtual microphone, which plays what the client records to
/// the apps on the host, and who is recording from it.
public struct MicrophoneState: Codable, Equatable {
    /// The device's name on the host; nil when the host has none.
    public var device: String?
    /// The apps recording from it right now, by name.
    public var recording: [String]

    public init(device: String?, recording: [String]) {
        self.device = device
        self.recording = recording
    }

    /// Some app on the host is listening.
    public var inUse: Bool { device != nil && !recording.isEmpty }
}

public enum HostMessage: Codable {
    case welcome(Welcome)
    /// Sent after `welcome` and whenever it changes, to clients of version 5
    /// and up. While an app records, the client sends its microphone's sound.
    case microphone(MicrophoneState)
    case stage(StageInfo)
    case stageClosed
    case windowList(windows: [WindowInfo], icons: [AppIcon])
    case pulled(windowID: UInt32, ok: Bool, message: String?)
    /// The answer to `place`: the rectangle the window took, which is not
    /// the one asked for when its app has a smallest or largest size. Nil
    /// when the window is gone.
    case placed(windowID: UInt32, frame: StageRect?)
    case preview(WindowPreview)
    /// The answer to `requestAppIcon`.
    case appIcon(AppIcon)
    case appList([LaunchableApp])
    case launchIcon(LaunchIcon)
    case appOpened(AppOpened)
    /// The shape of the host's desktop, for a client that asked to watch it.
    case desktop(HostDesktop)
    case geometry(Geometry)
    /// A cursor image the client has not seen yet; it also becomes current.
    case cursor(CursorShape)
    /// Switch to a cursor image sent earlier.
    case cursorID(UInt32)
    case cursorVisible(Bool)
    case clipboard(ClipboardContent)
    case menus(MenuBar)
    case shape(WindowShape)
    case pong(id: UInt32, clientTime: Double, hostTime: Double)
    case notice(String)
    /// The last message of a session the host ends on purpose, saying why,
    /// so that the client does not come straight back and take the Mac from
    /// whoever has it now. Sent to clients of protocol 4 and later.
    case goodbye(Farewell)
    /// The user pushed a window against the edge of the host's screen that
    /// faces the client: pull it and put it against the matching edge. Sent
    /// only to clients whose `Hello.handOver` is true.
    case handOver(HandOver)
    /// How a `dropFiles` went.
    case filesDropped(FileDropResult)
    /// What the client's user copied on the host, when it is files (or no
    /// longer is: no files). Sent only to clients whose `Hello.hostFiles` is
    /// true.
    case copiedFiles(CopiedFiles)
    /// The answer to `fetchCopiedFiles`: the files as they are now, whose
    /// bytes follow in `.file` frames under this drop's id.
    case sendingFiles(FileDrop)
    /// The files of `fetchCopiedFiles` could not be (all) read; any bytes
    /// of them already sent are to be thrown away.
    case sendingFailed(id: UInt32)
    /// Another device fetched one of this client's windows. Sent only to
    /// clients whose `Hello.multiDevice` is true; others get a `notice`.
    case windowTaken(WindowTaken)

    // The remote and files pages. Sent only to a client whose Hello says it takes them.
    // MARK: Sound remote (sound)
    case soundState(SoundState)
    /// The apps playing on the Mac, and those listened to.
    case soundApps([SoundApp])
    case soundListening(SoundListening)
    /// The answer to `ClientMessage.nowPlaying`.
    case nowPlaying(NowPlaying)

    // MARK: Screen remote (screen)
    /// How the Mac's screen is, in answer to each of the screen remote's
    /// messages but `screenshot` and `screenPicture`.
    case screenState(ScreenState)
    /// The answer to `ClientMessage.screenPicture`.
    case screenPicture(ScreenPicture)

    // MARK: Mac tools (tools)
    /// The answer to `ClientMessage.tools`. Only to a client whose
    /// `Hello.tools` is true.
    case tools(MacToolsReply)

    // MARK: Folders (folders)
    /// The answers to `ClientMessage.folders`. Only to a client whose
    /// `Hello.folders` is true.
    case folders(FolderReply)

    // MARK: Entire Screen (entire-screen)
    /// How the entire screen is for this client, in answer to
    /// `ClientMessage.entireScreen` and whenever it changes after that. Only
    /// to a client that asked.
    case entireScreen(EntireScreenInfo)
}

public enum Farewell: String, Codable {
    /// Another connection took this one's place: on a host that serves one
    /// device at a time any other device, on one that serves several the
    /// same device connecting again.
    case replaced
    /// Paperboat Host is quitting.
    case quitting
}
