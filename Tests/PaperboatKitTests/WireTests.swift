import XCTest
@testable import PaperboatKit

final class WireTests: XCTestCase {
    func testVideoHeaderRoundTrip() {
        let header = VideoFrameHeader(seq: 77, keyframe: true, captureTime: 123_456_789_012,
                                      encodeTime: 123_456_999_000, originX: 1480, originY: 714)
        let picture = Data([1, 2, 3, 4, 5])
        let decoded = VideoFrameHeader.decode(header.encoded(with: picture))
        XCTAssertEqual(decoded?.0, header)
        XCTAssertEqual(decoded?.1, picture)
    }

    func testVideoFormatRoundTrip() {
        let format = VideoFormat(codec: .hevc, width: 3024, height: 1964,
                                 parameterSets: [Data([1, 2]), Data([3]), Data([4, 5, 6])])
        XCTAssertEqual(VideoFormat.decode(format.encoded()), format)
    }

    func testTruncatedInputIsRejected() {
        XCTAssertNil(VideoFrameHeader.decode(Data([0, 0, 0])))
        XCTAssertNil(VideoFormat.decode(Data([1, 0, 10, 0, 10, 2, 0, 5, 1])))
    }

    func testMessagesRoundTrip() throws {
        let message = ClientMessage.mouse(MouseEvent(kind: .down, button: 0, x: 10.5, y: 20, clickCount: 2,
                                                     flags: 256, dx: 0, dy: 0, pressure: 1, time: 5))
        let data = try JSONEncoder().encode(message)
        guard case .mouse(let event) = try JSONDecoder().decode(ClientMessage.self, from: data) else {
            return XCTFail("wrong case")
        }
        XCTAssertEqual(event.kind, .down)
        XCTAssertEqual(event.clickCount, 2)
        XCTAssertEqual(event.x, 10.5)
    }

    /// The icon for the Dock: asked for by its app and size, and a host
    /// that knows nothing of it still makes a welcome a client can read.
    func testAppIconRoundTrip() throws {
        let ask = try JSONEncoder().encode(ClientMessage.requestAppIcon(pid: 412, side: 256))
        guard case .requestAppIcon(let pid, let side) = try JSONDecoder().decode(ClientMessage.self, from: ask) else {
            return XCTFail("wrong case")
        }
        XCTAssertEqual(pid, 412)
        XCTAssertEqual(side, 256)

        let answer = try JSONEncoder().encode(HostMessage.appIcon(AppIcon(pid: 412, png: Data([1, 2, 3]))))
        guard case .appIcon(let icon) = try JSONDecoder().decode(HostMessage.self, from: answer) else {
            return XCTFail("wrong case")
        }
        XCTAssertEqual(icon.pid, 412)
        XCTAssertEqual(icon.png, Data([1, 2, 3]))

        let old = Data(#"{"version":5,"hostName":"Mac","screenRecording":true,"accessibility":true}"#.utf8)
        XCTAssertNil(try JSONDecoder().decode(Welcome.self, from: old).appIcons)
        let new = try JSONEncoder().encode(Welcome(version: 5, hostName: "Mac", screenRecording: true,
                                                   accessibility: true, appIcons: true))
        XCTAssertEqual(try JSONDecoder().decode(Welcome.self, from: new).appIcons, true)
    }
}

final class HostDesktopTests: XCTestCase {
    /// A stage of 1512 points past the bottom right corner of a screen of
    /// 1194 by 834: the screen is the left 44 % of the top edge.
    func testOwnScreenAsPartOfTheBox() {
        let own = StageRect(x: 0, y: 0, width: 1194, height: 834)
        let desktop = HostDesktop(box: StageRect(x: 0, y: 0, width: 2706, height: 1721), own: own)
        XCTAssertEqual(desktop.acrossPercent, 0...44.12)
        XCTAssertEqual(desktop.downPercent, 0...48.46)
        XCTAssertEqual(desktop.withoutPaperboat.acrossPercent, 0...100)
        XCTAssertEqual(desktop.withoutPaperboat.downPercent, 0...100)
    }

    /// The own screen need not begin at the box's corner.
    func testOwnScreenInTheMiddle() {
        let desktop = HostDesktop(box: StageRect(x: -1000, y: 0, width: 4000, height: 1000),
                                  own: StageRect(x: 0, y: 0, width: 2000, height: 1000))
        XCTAssertEqual(desktop.acrossPercent, 25...75)
        XCTAssertEqual(desktop.downPercent, 0...100)
    }

    func testRoundTrip() throws {
        let desktop = HostDesktop(box: StageRect(x: 0, y: 0, width: 2706, height: 1721),
                                  own: StageRect(x: 0, y: 0, width: 1194, height: 834))
        let data = try JSONEncoder().encode(HostMessage.desktop(desktop))
        guard case .desktop(let back) = try JSONDecoder().decode(HostMessage.self, from: data) else {
            return XCTFail("wrong case")
        }
        XCTAssertEqual(back, desktop)
    }
}

final class StageMappingTests: XCTestCase {
    // A 1512x982 screen with a 33 pt menu bar; the stage has a 30 pt one.
    let mapping = StageMapping(localVisible: CGRect(x: 0, y: 0, width: 1512, height: 949),
                               stageVisible: CGRect(x: 0, y: 30, width: 1512, height: 949))

    func testTopLeftCornersCoincide() {
        let local = mapping.local(fromStage: CGRect(x: 0, y: 30, width: 400, height: 300))
        XCTAssertEqual(local, CGRect(x: 0, y: 649, width: 400, height: 300))
    }

    func testPointRoundTrip() {
        let stageRect = CGRect(x: 120, y: 200, width: 640, height: 480)
        let local = mapping.local(fromStage: stageRect)
        // The window's top-left corner on the local screen is (minX, maxY).
        let back = mapping.stage(fromLocal: CGPoint(x: local.minX, y: local.maxY))
        XCTAssertEqual(back, CGPoint(x: 120, y: 200))
    }

    func testOffsetScreen() {
        // A second screen to the left of and above the primary one.
        let m = StageMapping(localVisible: CGRect(x: -2304, y: 300, width: 2304, height: 1271),
                             stageVisible: CGRect(x: 0, y: 30, width: 2304, height: 1271))
        XCTAssertEqual(m.stage(fromLocal: CGPoint(x: -2304, y: 1571)), CGPoint(x: 0, y: 30))
        XCTAssertEqual(m.local(fromStage: CGRect(x: 10, y: 40, width: 100, height: 50)),
                       CGRect(x: -2294, y: 1511, width: 100, height: 50))
    }
}

final class RegionPolicyTests: XCTestCase {
    func testRegionCoversWindowAndStaysInsideStage() {
        var policy = RegionPolicy(stageWidth: 4608, stageHeight: 2592)
        let window = PixelRect(x: 1544, y: 778, width: 1520, height: 1096)
        let region = policy.region(around: window, now: 0)
        XCTAssertLessThanOrEqual(region.x, window.x)
        XCTAssertLessThanOrEqual(region.y, window.y)
        XCTAssertGreaterThanOrEqual(region.x + region.width, window.x + window.width)
        XCTAssertGreaterThanOrEqual(region.y + region.height, window.y + window.height)
        XCTAssertEqual(region.width % 2, 0)
        XCTAssertEqual(region.x % 2, 0)
        XCTAssertLessThan(region.area, 4608 * 2592 / 4)
    }

    func testMovingWindowKeepsSizeAndOffset() {
        var policy = RegionPolicy(stageWidth: 4608, stageHeight: 2592)
        let a = policy.region(around: PixelRect(x: 1000, y: 800, width: 1520, height: 1096), now: 0)
        let b = policy.region(around: PixelRect(x: 1300, y: 900, width: 1520, height: 1096), now: 0.1)
        XCTAssertEqual(a.width, b.width)
        XCTAssertEqual(a.height, b.height)
        // The window sits at the same place inside the picture before and after.
        XCTAssertEqual(1000 - a.x, 1300 - b.x)
        XCTAssertEqual(800 - a.y, 900 - b.y)
    }

    func testGrowsAtOnceShrinksLate() {
        var policy = RegionPolicy(stageWidth: 4608, stageHeight: 2592)
        let small = PixelRect(x: 1000, y: 800, width: 1000, height: 800)
        let big = PixelRect(x: 600, y: 300, width: 3000, height: 2000)
        let first = policy.region(around: small, now: 0)
        let grown = policy.region(around: big, now: 1)
        XCTAssertGreaterThan(grown.area, first.area)
        // Back to small: still the big size until the delay has passed.
        XCTAssertEqual(policy.region(around: small, now: 1.1).area, grown.area)
        XCTAssertEqual(policy.region(around: small, now: 2.5).area, grown.area)
        XCTAssertEqual(policy.region(around: small, now: 3.2).area, first.area)
    }

    func testWindowFillingStageUsesWholeStage() {
        var policy = RegionPolicy(stageWidth: 3024, stageHeight: 1958)
        let region = policy.region(around: PixelRect(x: 0, y: 60, width: 3024, height: 1898), now: 0)
        XCTAssertEqual(region, PixelRect(x: 0, y: 0, width: 3024, height: 1958))
    }

    func testRegionNearEdgeIsPushedInside() {
        var policy = RegionPolicy(stageWidth: 3024, stageHeight: 1958)
        let region = policy.region(around: PixelRect(x: 2400, y: 1500, width: 600, height: 400), now: 0)
        XCTAssertEqual(region.x + region.width, 3024)
        XCTAssertEqual(region.y + region.height, 1958)
        XCTAssertGreaterThanOrEqual(region.x, 0)
    }
}

final class TitleBarControlsTests: XCTestCase {
    private func window(_ id: UInt32, pid: Int32 = 7, layer: Int = 0, _ x: Double, _ y: Double, _ width: Double,
                        _ height: Double, pulled: Bool? = nil) -> StageWindow {
        StageWindow(id: id, pid: pid, layer: layer, frame: StageRect(x: x, y: y, width: width, height: height),
                    title: "", app: "", pulled: pulled)
    }

    /// As seen on macOS 27: a 66 by 20 window of the app over the buttons of
    /// its window, 12 and 4 points in from the corner.
    func testTheCoverOverAWindowsButtonsIsMarked() {
        var layout = [window(2, 162, 106, 66, 20), window(1, 150, 102, 900, 600, pulled: true)]
        TitleBarControls.mark(&layout)
        XCTAssertEqual(layout[0].controlsOf, 1)
        XCTAssertNil(layout[1].controlsOf)
    }

    func testItBelongsToTheWindowRightBehindIt() {
        // A dialog in front of the fetched window has the buttons.
        var layout = [window(3, 312, 204, 66, 20), window(2, 300, 200, 400, 300), window(1, 150, 102, 900, 600, pulled: true)]
        TitleBarControls.mark(&layout)
        XCTAssertEqual(layout[0].controlsOf, 2)
    }

    func testOtherSmallWindowsAreLeftAlone() {
        var layout = [
            window(2, 500, 400, 84, 30),              // in the middle of the window, not at its corner
            window(3, pid: 9, 162, 106, 66, 20),      // another app's
            window(4, layer: 101, 162, 106, 66, 20),  // a floating one
            window(5, 140, 106, 66, 20),              // sticks out of the window
            window(1, 150, 102, 900, 600, pulled: true),
        ]
        TitleBarControls.mark(&layout)
        XCTAssertEqual(layout.map(\.controlsOf), [nil, nil, nil, nil, nil])
    }

    func testAHostThatMarksNothingReadsAsBefore() throws {
        // What a host from before this sends: no such key.
        let old = #"{"id":1,"pid":7,"layer":0,"frame":{"x":0,"y":0,"width":10,"height":10},"title":"","app":""}"#
        XCTAssertNil(try JSONDecoder().decode(StageWindow.self, from: Data(old.utf8)).controlsOf)
    }
}

final class FloatingOwnerTests: XCTestCase {
    private func window(_ id: UInt32, pid: Int32, layer: Int = 0, _ x: Double, _ y: Double, _ width: Double,
                        _ height: Double) -> StageWindow {
        StageWindow(id: id, pid: pid, layer: layer, frame: StageRect(x: x, y: y, width: width, height: height),
                    title: "", app: "")
    }

    /// A browser's bookmarks menu: over the back window of its two, with
    /// another app's window in front of both.
    func testAMenuBelongsToItsAppsWindowUnderIt() {
        let ordinary = [window(1, pid: 9, 0, 0, 500, 400), window(2, pid: 7, 600, 0, 500, 400), window(3, pid: 7, 0, 300, 500, 400)]
        let menu = window(50, pid: 7, layer: 101, 100, 350, 200, 300)
        XCTAssertEqual(FloatingOwner.find(for: menu, among: ordinary)?.id, 3)
    }

    func testOffItsAppsWindowsItBelongsToTheFrontOne() {
        let ordinary = [window(1, pid: 9, 0, 0, 500, 400), window(2, pid: 7, 600, 0, 500, 400), window(3, pid: 7, 0, 300, 500, 400)]
        let candidates = window(50, pid: 7, layer: 20, 1200, 900, 300, 28)
        XCTAssertEqual(FloatingOwner.find(for: candidates, among: ordinary)?.id, 2)
    }

    func testOfAnAppWithoutAWindowItBelongsToTheWindowUnderItOrTheFrontOne() {
        let ordinary = [window(1, pid: 9, 0, 0, 500, 400), window(2, pid: 7, 600, 0, 500, 400)]
        XCTAssertEqual(FloatingOwner.find(for: window(50, pid: 0, layer: 101, 700, 100, 100, 100), among: ordinary)?.id, 2)
        XCTAssertEqual(FloatingOwner.find(for: window(51, pid: 0, layer: 101, 2000, 100, 100, 100), among: ordinary)?.id, 1)
        XCTAssertNil(FloatingOwner.find(for: window(52, pid: 0, layer: 101, 0, 0, 100, 100), among: []))
    }
}

final class LaunchableAppTests: XCTestCase {
    /// The host names its apps in its own language; the file keeps the
    /// name people type.
    func testASearchFindsAnAppByItsShownNameOrItsFile() {
        let app = LaunchableApp(path: "/Applications/WeChat.app", name: "微信", bundleID: "com.tencent.xinWeChat")
        XCTAssertTrue(app.matches("微信"))
        XCTAssertTrue(app.matches("wech"))
        XCTAssertFalse(app.matches("Applications"))
        XCTAssertFalse(app.matches("app"))
    }

    func testTheNewMessagesSurviveTheWire() throws {
        let asked = try JSONDecoder().decode(ClientMessage.self, from: JSONEncoder().encode(ClientMessage.openApp(path: "/Applications/Maps.app")))
        guard case .openApp(let path) = asked else { return XCTFail("not openApp") }
        XCTAssertEqual(path, "/Applications/Maps.app")
        let opened = AppOpened(path: "/Applications/Maps.app", windowID: 7)
        let answer = try JSONDecoder().decode(HostMessage.self, from: JSONEncoder().encode(HostMessage.appOpened(opened)))
        guard case .appOpened(let back) = answer else { return XCTFail("not appOpened") }
        XCTAssertEqual(back, opened)
    }

    /// A host from before this says nothing of apps, and is not asked.
    func testAnOlderHostsWelcomeHasNoApps() throws {
        let old = #"{"version":5,"hostName":"Mac","screenRecording":true,"accessibility":true,"appIcons":true}"#
        XCTAssertNil(try JSONDecoder().decode(Welcome.self, from: Data(old.utf8)).apps)
    }
}

final class NearestPointTests: XCTestCase {
    /// The Mac mini as on 2026-12-08: an iPad of 1194 by 834 points, the
    /// stage past its bottom right corner.
    private let iPad = CGRect(x: 0, y: 0, width: 1194, height: 834)

    func testAPointOnTheStageGoesToTheNearestEdgeOfTheRealScreen() {
        XCTAssertEqual(NearestPoint.on([iPad], to: CGPoint(x: 1500, y: 1200)), CGPoint(x: 1193, y: 833))
        XCTAssertEqual(NearestPoint.on([iPad], to: CGPoint(x: 600, y: 1200)), CGPoint(x: 600, y: 833))
    }

    func testAPointOnAScreenStays() {
        XCTAssertEqual(NearestPoint.on([iPad], to: CGPoint(x: 10, y: 20)), CGPoint(x: 10, y: 20))
    }

    func testTheNearerOfTwoScreens() {
        let other = CGRect(x: -1512, y: 0, width: 1512, height: 982)
        XCTAssertEqual(NearestPoint.on([iPad, other], to: CGPoint(x: -100, y: 1000)), CGPoint(x: -100, y: 981))
        XCTAssertNil(NearestPoint.on([], to: .zero))
    }

    func testStreamingAdditionsAreOptionalBothWays() throws {
        let received = try JSONDecoder().decode(ClientMessage.self, from: JSONEncoder().encode(ClientMessage.videoReceived(bytes: 5_000_000_000)))
        guard case .videoReceived(let bytes) = received else { return XCTFail("\(received)") }
        XCTAssertEqual(bytes, 5_000_000_000)
        // An older client's hello and an older host's welcome say nothing.
        let hello = try JSONDecoder().decode(Hello.self, from: Data(#"{"version":5,"clientName":"iPhone"}"#.utf8))
        XCTAssertNil(hello.soundCodecs)
        let old = #"{"version":5,"hostName":"Mac","screenRecording":true,"accessibility":true}"#
        XCTAssertNil(try JSONDecoder().decode(Welcome.self, from: Data(old.utf8)).videoReceipts)
    }
}
