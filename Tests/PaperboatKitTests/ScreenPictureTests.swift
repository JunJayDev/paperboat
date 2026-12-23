import CoreGraphics
import ImageIO
import XCTest
@testable import PaperboatKit

final class ScreenPictureTests: XCTestCase {
    /// Noise, which hardly compresses: the hardest picture to keep small.
    private func image(_ width: Int, _ height: Int, seed: UInt64) -> CGImage {
        var state = seed | 1
        let pixels = (0..<(width * height * 4)).map { _ -> UInt8 in
            state ^= state << 13; state ^= state >> 7; state ^= state << 17
            return UInt8(truncatingIfNeeded: state)
        }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                       provider: CGDataProvider(data: Data(pixels) as CFData)!, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
    }

    func testAPictureKeepsToTheSizeAndBytesAskedFor() throws {
        let request = ScreenPictureRequest(id: 7, area: .whole, width: 416, height: 496, bytes: 44_000)
        let answer = ScreenPicture.answer(request, with: image(1200, 800, seed: 3), of: .whole, aspect: 1.5, windows: [])
        XCTAssertEqual(answer.state, .picture)
        XCTAssertEqual(answer.id, 7)
        let data = try XCTUnwrap(answer.data)
        XCTAssertLessThanOrEqual(data.count, 44_000)
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        let picture = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertEqual(picture.width, 416)
        XCTAssertEqual(picture.height, 277)
    }

    func testARequestForAWindowSurvivesTheWireAndOneWithoutStillReads() throws {
        let request = ScreenPictureRequest(id: 3, window: 81, area: .whole, width: 10, height: 10, bytes: 1000)
        XCTAssertEqual(try JSONDecoder().decode(ScreenPictureRequest.self, from: JSONEncoder().encode(request)), request)
        let plain = #"{"id":3,"area":{"x":0,"y":0,"width":1,"height":1},"width":10,"height":10,"bytes":1000}"#
        XCTAssertNil(try JSONDecoder().decode(ScreenPictureRequest.self, from: Data(plain.utf8)).window)
    }

    func testNothingIsSentAgainWhenNothingChanged() throws {
        var request = ScreenPictureRequest(id: 1, area: .whole, width: 200, height: 200, bytes: 60_000)
        let first = ScreenPicture.answer(request, with: image(400, 300, seed: 5), of: .whole, aspect: 4 / 3, windows: [])
        request.have = try XCTUnwrap(first.mark)
        let again = ScreenPicture.answer(request, with: image(400, 300, seed: 5), of: .whole, aspect: 4 / 3, windows: [])
        XCTAssertEqual(again.state, .same)
        XCTAssertNil(again.data)
        let changed = ScreenPicture.answer(request, with: image(400, 300, seed: 6), of: .whole, aspect: 4 / 3, windows: [])
        XCTAssertEqual(changed.state, .picture)
        XCTAssertNotEqual(changed.mark, first.mark)
    }

    func testPicturesAreNeverEnlargedNorLargerThanAHostMakes() {
        let request = ScreenPictureRequest(id: 1, area: .whole, width: 100_000, height: 100_000, bytes: 1)
        XCTAssertEqual(request.pixels(for: CGSize(width: 300, height: 200)).width, 300)
        XCTAssertEqual(request.pixels(for: CGSize(width: 4000, height: 2000)).width, 1024)
        XCTAssertEqual(request.pixels(for: CGSize(width: 4000, height: 2000)).height, 512)
    }

    func testAnAreaIsKeptOnTheDisplay() {
        XCTAssertEqual(PictureArea(x: 0.9, y: -1, width: 0.5, height: 2).kept, PictureArea(x: 0.5, y: 0, width: 0.5, height: 1))
        XCTAssertNil(PictureArea(x: .nan, y: 0, width: 1, height: 1).kept)
        XCTAssertNil(PictureArea(x: 0, y: 0, width: 0, height: 1).kept)
        let display = CGRect(x: 100, y: 0, width: 1000, height: 500)
        XCTAssertEqual(PictureArea(CGRect(x: 0, y: 250, width: 600, height: 500), on: display),
                       PictureArea(x: 0, y: 0.5, width: 0.5, height: 0.5))
        XCTAssertNil(PictureArea(CGRect(x: 2000, y: 0, width: 10, height: 10), on: display))
    }

    func testTheMessagesSurviveTheWire() throws {
        let request = ClientMessage.screenPicture(ScreenPictureRequest(id: 3, area: PictureArea(x: 0.25, y: 0, width: 0.5, height: 1),
                                                                       width: 416, height: 496, bytes: 44_000, have: "ab"))
        guard case .screenPicture(let read) = try JSONDecoder().decode(ClientMessage.self, from: JSONEncoder().encode(request)) else {
            return XCTFail("not a picture request")
        }
        XCTAssertEqual(read.have, "ab")
        let answer = HostMessage.screenPicture(ScreenPicture(id: 3, state: .picture, data: Data([1, 2]), mark: "cd", area: .whole,
                                                             aspect: 1.6, windows: [.whole]))
        guard case .screenPicture(let back) = try JSONDecoder().decode(HostMessage.self, from: JSONEncoder().encode(answer)) else {
            return XCTFail("not a picture")
        }
        XCTAssertEqual(back.data, Data([1, 2]))
        XCTAssertEqual(back.windows, [.whole])
    }
}
