import Foundation
import PaperboatKit
import XCTest

/// The screen remote's messages and the rules both ends keep: which Keep
/// Awake durations a host takes, its time counted on each end's clock,
/// brightness levels and steps, the slide keys a host posts without a
/// stage, and the names of a screenshot's files.
final class ScreenRemoteTests: XCTestCase {
    private func roundTrip(_ message: ClientMessage) throws -> ClientMessage {
        try JSONDecoder().decode(ClientMessage.self, from: JSONEncoder().encode(message))
    }

    func testClientMessagesSurviveTheWire() throws {
        guard case .screenStatus = try roundTrip(.screenStatus) else { return XCTFail("screenStatus") }
        guard case .screenBrightness(let display, let level) = try roundTrip(.screenBrightness(display: 69_733_632, level: 0.4)) else {
            return XCTFail("screenBrightness")
        }
        XCTAssertEqual(display, 69_733_632)
        XCTAssertEqual(level, 0.4)
        guard case .screenBrightnessStep(let stepped, let up) = try roundTrip(.screenBrightnessStep(display: 1, up: false)) else {
            return XCTFail("screenBrightnessStep")
        }
        XCTAssertEqual(stepped, 1)
        XCTAssertFalse(up)
        for action in ScreenAction.allCases {
            guard case .screenAction(let back) = try roundTrip(.screenAction(action)) else { return XCTFail("\(action)") }
            XCTAssertEqual(back, action)
        }
        for (on, seconds) in [(true, 3600.0 as Double?), (true, nil), (false, nil)] {
            guard case .screenKeepAwake(let backOn, let backSeconds) = try roundTrip(.screenKeepAwake(on: on, seconds: seconds)) else {
                return XCTFail("screenKeepAwake")
            }
            XCTAssertEqual(backOn, on)
            XCTAssertEqual(backSeconds, seconds)
        }
        guard case .screenshot(let id) = try roundTrip(.screenshot(id: 4_000_000_001)) else { return XCTFail("screenshot") }
        XCTAssertEqual(id, 4_000_000_001)
    }

    func testStateSurvivesTheWire() throws {
        let state = ScreenState(displays: [ScreenDisplay(id: 1, name: "Built-in Retina Display", builtIn: true, brightness: 0.62),
                                           ScreenDisplay(id: 2, name: "Studio Display", builtIn: false, brightness: nil)],
                                keepAwake: KeepAwakeState(duration: 3600, secondsLeft: 1234.5), displaysAsleep: true)
        let data = try JSONEncoder().encode(HostMessage.screenState(state))
        guard case .screenState(let back) = try JSONDecoder().decode(HostMessage.self, from: data) else { return XCTFail() }
        XCTAssertEqual(back, state)
        let off = ScreenState(displays: [], keepAwake: nil)
        guard case .screenState(let backOff) = try JSONDecoder().decode(HostMessage.self, from: JSONEncoder().encode(HostMessage.screenState(off))) else {
            return XCTFail()
        }
        XCTAssertEqual(backOff, off)
        // From a host that cannot turn its displays on again.
        XCTAssertNil(try JSONDecoder().decode(ScreenState.self, from: Data(#"{"displays":[]}"#.utf8)).displaysAsleep)
    }

    /// A capability each way, set after the initializer; absent from an
    /// older peer's hello and welcome.
    func testCapabilities() throws {
        var hello = Hello(version: 6, clientName: "iPhone")
        hello.screenRemote = true
        XCTAssertEqual(try JSONDecoder().decode(Hello.self, from: JSONEncoder().encode(hello)).screenRemote, true)
        let oldHello = #"{"version":6,"clientName":"iPhone"}"#
        XCTAssertNil(try JSONDecoder().decode(Hello.self, from: Data(oldHello.utf8)).screenRemote)

        var welcome = Welcome(version: 6, hostName: "Mac mini", screenRecording: true, accessibility: true)
        welcome.screenRemote = true
        XCTAssertEqual(try JSONDecoder().decode(Welcome.self, from: JSONEncoder().encode(welcome)).screenRemote, true)
        let oldWelcome = #"{"version":6,"hostName":"Mac mini","screenRecording":true,"accessibility":true}"#
        XCTAssertNil(try JSONDecoder().decode(Welcome.self, from: Data(oldWelcome.utf8)).screenRemote)
    }

    func testKeepAwakeDurations() {
        for seconds in KeepAwake.choices { XCTAssertTrue(KeepAwake.accepts(seconds), "\(String(describing: seconds))") }
        XCTAssertTrue(KeepAwake.accepts(nil))
        XCTAssertTrue(KeepAwake.accepts(60))
        XCTAssertTrue(KeepAwake.accepts(KeepAwake.longest))
        for seconds in [59, KeepAwake.longest + 1, -3600, 0, .nan, .infinity, -.infinity] {
            XCTAssertFalse(KeepAwake.accepts(seconds), "\(seconds)")
        }
    }

    func testKeepAwakeClock() {
        let clock = KeepAwakeClock(started: 100, duration: 3600)
        XCTAssertEqual(clock.secondsLeft(at: 100), 3600)
        XCTAssertEqual(clock.secondsLeft(at: 1900), 1800)
        XCTAssertFalse(clock.expired(at: 3699))
        XCTAssertTrue(clock.expired(at: 3700))
        XCTAssertEqual(clock.secondsLeft(at: 9999), 0)
        XCTAssertEqual(clock.state(at: 1900), KeepAwakeState(duration: 3600, secondsLeft: 1800))

        let forever = KeepAwakeClock(started: 100, duration: nil)
        XCTAssertNil(forever.secondsLeft(at: 1_000_000))
        XCTAssertFalse(forever.expired(at: 1_000_000))
        XCTAssertEqual(forever.state(at: 5), KeepAwakeState(duration: nil, secondsLeft: nil))
    }

    /// The device counts the time left from when the state arrived.
    func testKeepAwakeEnds() {
        let received = Date(timeIntervalSince1970: 1_000_000)
        XCTAssertEqual(KeepAwakeState(duration: 3600, secondsLeft: 600).ends(receivedAt: received),
                       Date(timeIntervalSince1970: 1_000_600))
        XCTAssertNil(KeepAwakeState(duration: nil, secondsLeft: nil).ends(receivedAt: received))
    }

    func testBrightnessLevels() {
        XCTAssertEqual(Brightness.level(0.4), 0.4)
        XCTAssertEqual(Brightness.level(-2), 0)
        XCTAssertEqual(Brightness.level(7), 1)
        XCTAssertNil(Brightness.level(.nan))
        XCTAssertNil(Brightness.level(.infinity))
    }

    func testBrightnessSteps() {
        // 0.62 is nearest the tenth of sixteen steps.
        XCTAssertEqual(Brightness.step(from: 0.62, up: true), 11 / 16)
        XCTAssertEqual(Brightness.step(from: 0.62, up: false), 9 / 16)
        XCTAssertEqual(Brightness.step(from: 0.5, up: true), 9 / 16)
        XCTAssertEqual(Brightness.step(from: 0, up: false), 0)
        XCTAssertEqual(Brightness.step(from: 1, up: true), 1)
        XCTAssertEqual(Brightness.step(from: 1 / 16, up: false), 0)
        XCTAssertEqual(Brightness.step(from: .nan, up: true), 1 / 16)
        // Sixteen presses go from dark to full.
        var level = 0.0
        for _ in 0..<16 { level = Brightness.step(from: level, up: true) }
        XCTAssertEqual(level, 1)
    }

    func testSlideKeys() {
        XCTAssertEqual(SlideKey.previous.keyCode, MacKey.left)
        XCTAssertEqual(SlideKey.next.keyCode, MacKey.right)
        XCTAssertEqual(SlideKey.end.keyCode, MacKey.escape)
        for key in SlideKey.allCases { XCTAssertTrue(SlideKey.isSlideKey(key.keyCode)) }
        // Nothing else goes through without a stage: not Q (Command-Q),
        // not Return, not the up and down arrows.
        for code: UInt16 in [12, MacKey.returnKey, MacKey.up, MacKey.down, MacKey.command, MacKey.space] {
            XCTAssertFalse(SlideKey.isSlideKey(code), "\(code)")
        }
    }

    func testScreenshotNames() {
        let date = Date(timeIntervalSince1970: 1_798_975_815) // 2027-01-03 11:30:15 UTC
        let utc = TimeZone(identifier: "UTC")!
        XCTAssertEqual(ScreenshotName.files(at: date, count: 1, timeZone: utc), ["Screenshot 2027-01-03 at 11.30.15.png"])
        XCTAssertEqual(ScreenshotName.files(at: date, count: 3, timeZone: utc),
                       ["Screenshot 2027-01-03 at 11.30.15.png", "Screenshot 2027-01-03 at 11.30.15 (2).png",
                        "Screenshot 2027-01-03 at 11.30.15 (3).png"])
        XCTAssertEqual(ScreenshotName.files(at: date, count: 0, timeZone: utc), [])
        // Already a safe file name: what the device saves it under.
        for name in ScreenshotName.files(at: date, count: 2, timeZone: utc) { XCTAssertEqual(FileDrop.safeName(name), name) }
    }
}
