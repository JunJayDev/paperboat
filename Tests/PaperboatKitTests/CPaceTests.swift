import CryptoKit
import XCTest
@testable import PaperboatKit

/// The test vectors of draft-irtf-cfrg-cpace-21, appendix B.1 (X25519, SHA-512).
final class CPaceTests: XCTestCase {
    private func hex(_ text: String) -> Data {
        let digits = text.filter { !$0.isWhitespace }
        return Data(stride(from: 0, to: digits.count, by: 2).map { i in
            let start = digits.index(digits.startIndex, offsetBy: i)
            return UInt8(digits[start...digits.index(after: start)], radix: 16)!
        })
    }

    private let secret = Data("Password".utf8)
    private lazy var channel = hex("0b415f696e69746961746f720b425f726573706f6e646572")
    private lazy var session = hex("7e4b4791d6a8ef019b936c79fb7f2c57")

    func testGenerator() {
        XCTAssertEqual(CPace.generator(secret: secret, channel: channel, session: session),
                       hex("d04bf6d41f6a289632a2e929fa29bebd51092512a7829fdde7d314b62f05a73f"))
    }

    func testTheWholeExchange() throws {
        let a = try CPace.Share(secret: secret, channel: channel, session: session, scalar: .init(
            rawRepresentation: hex("21b4f4bd9e64ed355c3eb676a28ebedaf6d8f17bdc365995b319097153044080")))
        let b = try CPace.Share(secret: secret, channel: channel, session: session, scalar: .init(
            rawRepresentation: hex("848b0779ff415f0af4ea14df9dd1d3c29ac41d836c7808896c4eba19c51ac40a")))
        XCTAssertEqual(a.point, hex("1d13c89278cdadd826f6d8d7f887701430f8380ddc17611cdd6dc989ce0c9f32"))
        XCTAssertEqual(b.point, hex("248cccf6d5cdc3646f0ad593f9e6cef4e69d4945f8372e623512ecea32185623"))
        let from = (a.point, Data("ADa".utf8)), to = (b.point, Data("ADb".utf8))
        let expected = hex("""
            6e19b875f7a561d6b3ca3dbb9ef42ac55de3e717881018204b8922b4
            d5e53bb2aa82c300bea7b65d2b671da71922ddf6472301b79bc270ad
            fa8bf413285f2263
            """)
        XCTAssertEqual(try a.key(with: b.point, initiator: from, responder: to), expected)
        XCTAssertEqual(try b.key(with: a.point, initiator: from, responder: to), expected)
    }

    func testPointsThatWouldGiveAKnownKeyAreRefused() throws {
        let scalar = try Curve25519.KeyAgreement.PrivateKey(
            rawRepresentation: hex("af46e36bf0527c9d3b16154b82465edd62144c0ac1fc5a18506a2244ba449aff"))
        for point in ["0000000000000000000000000000000000000000000000000000000000000000",
                      "0100000000000000000000000000000000000000000000000000000000000000",
                      "ecffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff7f",
                      "e0eb7a7c3b41b8ae1656e3faf19fc46ada098deb9c32b1fd866205165f49b800",
                      "5f9c95bca3508c24b1d0b1559c83ef5b04445cc4581c8e86d8224eddd09f1157",
                      "edffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff7f",
                      "eeffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff7f"] {
            XCTAssertThrowsError(try CPace.multiply(scalar, hex(point)), point)
        }
        XCTAssertThrowsError(try CPace.multiply(scalar, Data([1, 2, 3])))
        // The top bit is ignored, as X25519 has it.
        for (point, result) in [("daffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff",
                                 "d8e2c776bbacd510d09fd9278b7edcd25fc5ae9adfba3b6e040e8d3b71b21806"),
                                ("4c9c95bca3508c24b1d0b1559c83ef5b04445cc4581c8e86d8224eddd09f11d7",
                                 "993c6ad11c4c29da9a56f7691fd0ff8d732e49de6250b6c2e80003ff4629a175")] {
            XCTAssertEqual(try CPace.multiply(scalar, hex(point)), hex(result))
        }
    }

    func testAnotherSecretChannelOrSessionGivesAnotherKey() throws {
        func key(_ s: String, _ c: String, _ i: String) throws -> Data {
            let a = try CPace.Share(secret: Data("123456".utf8), channel: Data("ab".utf8), session: Data("1".utf8))
            let b = try CPace.Share(secret: Data(s.utf8), channel: Data(c.utf8), session: Data(i.utf8))
            let from = (a.point, Data("client".utf8)), to = (b.point, Data("host".utf8))
            let same = try a.key(with: b.point, initiator: from, responder: to) == b.key(with: a.point, initiator: from, responder: to)
            return Data([same ? 1 : 0])
        }
        XCTAssertEqual(try key("123456", "ab", "1"), Data([1]))
        XCTAssertEqual(try key("123457", "ab", "1"), Data([0]))
        XCTAssertEqual(try key("123456", "ac", "1"), Data([0]))
        XCTAssertEqual(try key("123456", "ab", "2"), Data([0]))
    }
}
