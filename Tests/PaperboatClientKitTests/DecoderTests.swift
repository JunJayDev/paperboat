import PaperboatKit
import XCTest
@testable import PaperboatClientKit

/// What needs no real picture: that whoever feeds the decoder is told to ask
/// for a keyframe whenever nothing can be shown.
final class DecoderTests: XCTestCase {
    private func header(_ seq: UInt32, keyframe: Bool) -> VideoFrameHeader {
        VideoFrameHeader(seq: seq, keyframe: keyframe, captureTime: 0, encodeTime: 0, originX: 0, originY: 0)
    }

    func testAFormatThatCannotBeUsedAsksForAKeyframe() {
        let decoder = Decoder()
        var failures = 0
        decoder.onFailure = { failures += 1 }
        XCTAssertFalse(decoder.configure(VideoFormat(codec: .hevc, width: 100, height: 100,
                                                     parameterSets: [Data([1, 2, 3])])))
        XCTAssertEqual(failures, 1)
        // The keyframe that came with it is no use either.
        decoder.decode(header(1, keyframe: true), Data([0, 0, 0, 1, 2]))
        XCTAssertEqual(failures, 2)
        XCTAssertFalse(decoder.configure(VideoFormat(codec: .hevc, width: 100, height: 100,
                                                     parameterSets: [Data([1]), Data(), Data([3])])))
        XCTAssertEqual(failures, 3)
    }

    func testEveryPictureThatCannotBeReadSaysSo() {
        let decoder = Decoder()
        var failures = 0
        decoder.onFailure = { failures += 1 }
        decoder.onPicture = { _, _, _ in XCTFail("nothing to show") }
        for seq in 1...3 { decoder.decode(header(UInt32(seq), keyframe: false), Data([0, 0, 0, 1, 2])) }
        XCTAssertEqual(failures, 3)
    }
}
