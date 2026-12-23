import CoreGraphics
import XCTest
@testable import PaperboatKit

final class EntireScreenTests: XCTestCase {
    private let builtIn = HostDisplay(id: 1, name: "Built-in Retina Display", width: 1512, height: 982, scale: 2, main: true)
    private let studio = HostDisplay(id: 5, name: "Studio Display", width: 2560, height: 1440, scale: 2, main: false)

    // MARK: Messages, and what an older peer gets

    func testTheRequestAndTheAnswerSurviveTheWire() throws {
        let request = EntireScreenRequest(display: 5, maxSide: 2556, pointer: false, refreshRate: 120)
        let asked = try JSONDecoder().decode(ClientMessage.self, from: JSONEncoder().encode(ClientMessage.entireScreen(request)))
        guard case .entireScreen(let back) = asked else { return XCTFail("not an entire screen request") }
        XCTAssertEqual(back, request)

        let info = EntireScreenInfo(state: .live, display: studio, displays: [builtIn, studio], pixelWidth: 3840, pixelHeight: 2160)
        let said = try JSONDecoder().decode(HostMessage.self, from: JSONEncoder().encode(HostMessage.entireScreen(info)))
        guard case .entireScreen(let told) = said else { return XCTFail("not an entire screen answer") }
        XCTAssertEqual(told, info)
    }

    func testStoppingIsARequestWithNothingInIt() throws {
        let stop = try JSONDecoder().decode(ClientMessage.self, from: JSONEncoder().encode(ClientMessage.entireScreen(nil)))
        guard case .entireScreen(let request) = stop else { return XCTFail("not an entire screen request") }
        XCTAssertNil(request)
    }

    func testAnOlderHostsWelcomeDoesNotOfferIt() throws {
        // What a host from before Entire Screen sends: no such field.
        let old = #"{"version":6,"hostName":"Mac mini","screenRecording":true,"accessibility":true,"screenRemote":true}"#
        let welcome = try JSONDecoder().decode(Welcome.self, from: Data(old.utf8))
        XCTAssertNil(welcome.entireScreen)
        XCTAssertNotEqual(welcome.entireScreen, true)
    }

    func testAWelcomeThatDoesNotOfferItSaysNothingOfIt() throws {
        // Nothing an older client would have to skip, and no version change.
        let silent = Welcome(version: Paperboat.protocolVersion, hostName: "Mac", screenRecording: true, accessibility: true)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(silent), as: UTF8.self).contains("entireScreen"))
        var offering = silent
        offering.entireScreen = true
        XCTAssertEqual(try JSONDecoder().decode(Welcome.self, from: JSONEncoder().encode(offering)).entireScreen, true)
        XCTAssertEqual(offering.version, silent.version)
    }

    func testAnOlderPeerCannotReadTheNewMessagesSoItIsNeverSentThem() {
        // An older host or client knows no such case: decoding fails, which
        // is why the request goes only to a host that offers it and the
        // answer only to a client that asked.
        let unknown = #"{"somethingNewer":{"_0":{}}}"#
        XCTAssertThrowsError(try JSONDecoder().decode(ClientMessage.self, from: Data(unknown.utf8)))
        XCTAssertThrowsError(try JSONDecoder().decode(HostMessage.self, from: Data(unknown.utf8)))
    }

    func testARequestFromALaterVersionWithFewerFieldsStillReads() throws {
        let plain = #"{"pointer":true}"#
        let request = try JSONDecoder().decode(EntireScreenRequest.self, from: Data(plain.utf8))
        XCTAssertNil(request.display)
        XCTAssertNil(request.maxSide)
        XCTAssertNil(request.refreshRate)
    }

    // MARK: Which display

    func testTheMainDisplayComesFirstAndIsShownUnlessAnotherIsAskedFor() {
        let listed = HostDisplay.mainFirst([studio, builtIn])
        XCTAssertEqual(listed.map(\.id), [1, 5])
        XCTAssertEqual(HostDisplay.choose(nil, among: listed)?.id, 1)
        XCTAssertEqual(HostDisplay.choose(5, among: listed)?.id, 5)
    }

    func testADisplayThatIsGoneGivesWayToTheMainOne() {
        XCTAssertEqual(HostDisplay.choose(5, among: [builtIn])?.id, 1)
        // No main one among them (the Mac's main display is a stage's): the first.
        XCTAssertEqual(HostDisplay.choose(9, among: [studio])?.id, 5)
        XCTAssertNil(HostDisplay.choose(nil, among: []))
    }

    // MARK: The picture and the display's points

    func testADisplayWithinTheLimitIsSentAsItIs() {
        let size = EntireScreenPicture.size(pixels: CGSize(width: 3024, height: 1964), maxSide: nil)
        XCTAssertEqual(size.width, 3024)
        XCTAssertEqual(size.height, 1964)
    }

    func testALargerDisplayIsMadeSmallerAndKeepsItsShape() {
        let size = EntireScreenPicture.size(pixels: CGSize(width: 5120, height: 2880), maxSide: nil)
        XCTAssertEqual(size.width, 3840)
        XCTAssertEqual(size.height, 2160)
        let asked = EntireScreenPicture.size(pixels: CGSize(width: 5120, height: 2880), maxSide: 1920)
        XCTAssertEqual(asked.width, 1920)
        XCTAssertEqual(asked.height, 1080)
        // A display on its side: the longer side is the one that counts.
        let upright = EntireScreenPicture.size(pixels: CGSize(width: 2880, height: 5120), maxSide: 1920)
        XCTAssertEqual(upright.width, 1080)
        XCTAssertEqual(upright.height, 1920)
    }

    func testPicturesHaveEvenSidesWhateverIsAskedFor() {
        for side in [321, 999, 1001, 1919, 2555] {
            let size = EntireScreenPicture.size(pixels: CGSize(width: 3024, height: 1964), maxSide: side)
            XCTAssertEqual(size.width % 2, 0)
            XCTAssertEqual(size.height % 2, 0)
            XCTAssertLessThanOrEqual(max(size.width, size.height), side + 1)
        }
        // Nothing asks the encoder for a picture of no size, or one above its limit.
        let tiny = EntireScreenPicture.size(pixels: CGSize(width: 3024, height: 1964), maxSide: 1)
        XCTAssertEqual(tiny.width, 320)
        let huge = EntireScreenPicture.size(pixels: CGSize(width: 6016, height: 3384), maxSide: 100_000)
        XCTAssertEqual(huge.width, EntireScreenPicture.limit)
    }

    func testAPixelOfTheSmallerPictureIsAPointOfTheDisplay() {
        let display = CGSize(width: 2560, height: 1440), picture = CGSize(width: 1920, height: 1080)
        let middle = EntireScreenPicture.displayPoint(ofPixel: CGPoint(x: 960, y: 540), picture: picture, display: display)
        XCTAssertEqual(middle.x, 1280, accuracy: 1e-9)
        XCTAssertEqual(middle.y, 720, accuracy: 1e-9)
        let corner = CGPoint(x: 2559, y: 1439)
        let back = EntireScreenPicture.displayPoint(ofPixel: EntireScreenPicture.pixel(ofDisplayPoint: corner, picture: picture, display: display),
                                                    picture: picture, display: display)
        XCTAssertEqual(back.x, corner.x, accuracy: 1e-9)
        XCTAssertEqual(back.y, corner.y, accuracy: 1e-9)
        XCTAssertEqual(EntireScreenPicture.displayPoint(ofPixel: CGPoint(x: 5, y: 5), picture: .zero, display: display), .zero)
    }

    // MARK: What is dropped

    func testInputIsTakenOnlyWhileTheDisplayShows() {
        func info(_ state: EntireScreenInfo.State, _ display: HostDisplay?) -> EntireScreenInfo {
            EntireScreenInfo(state: state, display: display, displays: [builtIn])
        }
        XCTAssertTrue(info(.live, builtIn).takesInput)
        // Nobody sees what a click would land on.
        XCTAssertFalse(info(.asleep, builtIn).takesInput)
        XCTAssertFalse(info(.locked, builtIn).takesInput)
        XCTAssertFalse(info(.failed, builtIn).takesInput)
        XCTAssertFalse(info(.ended, nil).takesInput)
        XCTAssertFalse(info(.live, nil).takesInput)
    }

    func testAPressOnTheDesktopIsLeftOutOnAStageAndGoesThroughOnADisplayOfTheMac() {
        let stage = DisplayInputRules.stage(bottomMargin: 2)
        XCTAssertTrue(stage.leavesOut(pressOnDesktop: true))
        XCTAssertFalse(stage.leavesOut(pressOnDesktop: false))
        // The desktop is part of what Entire Screen shows: a click on it is meant.
        XCTAssertFalse(DisplayInputRules.ownDisplay.leavesOut(pressOnDesktop: true))
    }

    func testThePointerIsNotTakenBackNorKeptOffTheDockOnADisplayOfTheMac() {
        XCTAssertTrue(DisplayInputRules.stage(bottomMargin: 2).returnsPointer)
        XCTAssertFalse(DisplayInputRules.ownDisplay.returnsPointer)
        XCTAssertEqual(DisplayInputRules.ownDisplay.bottomMargin, 0)
        // The display's last row of points is where its Dock is called up.
        let bounds = CGRect(x: 0, y: 0, width: 1512, height: 982)
        XCTAssertEqual(DisplayInputRules.ownDisplay.global(CGPoint(x: 700, y: 981), in: bounds).y, 981)
        XCTAssertEqual(DisplayInputRules.stage(bottomMargin: 2).global(CGPoint(x: 700, y: 981), in: bounds).y, 979)
    }

    func testAPointLandsOnTheDisplayShownAndOnNoOther() {
        // A second display to the left of and above the main one.
        let bounds = CGRect(x: -2560, y: -458, width: 2560, height: 1440)
        let rules = DisplayInputRules.ownDisplay
        XCTAssertEqual(rules.global(CGPoint(x: 10, y: 20), in: bounds), CGPoint(x: -2550, y: -438))
        // Past its edges: kept inside, never on the display next to it.
        XCTAssertEqual(rules.global(CGPoint(x: 2600, y: 1500), in: bounds), CGPoint(x: -1, y: 981))
        XCTAssertEqual(rules.global(CGPoint(x: -40, y: -40), in: bounds), CGPoint(x: -2560, y: -458))
    }
}
