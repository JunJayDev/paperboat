import CryptoKit
import Foundation

/// CPace (draft-irtf-cfrg-cpace-21), suite CPACE-X25519-SHA512: two sides
/// that know the same short secret, a six-digit number or a password, agree
/// on a strong key. Neither someone listening nor someone in the middle
/// learns anything to try secrets against afterwards: a guess takes a whole
/// exchange with one of the two, and is one guess.
///
/// Apple's frameworks have no such exchange for apps. The curve is
/// CryptoKit's; only the step it lacks, turning the secret into a point of
/// the curve (Elligator 2), is here. `CPaceTests` runs the draft's own test
/// vectors.
enum CPace {
    /// `H.s_in_bytes` of SHA-512.
    private static let hashBlock = 128
    private static let name = Data("CPace255".utf8)

    /// One side's part in an exchange. Made for one exchange, never reused.
    struct Share {
        private let scalar: Curve25519.KeyAgreement.PrivateKey
        private let session: Data
        /// What the other side is sent.
        let point: Data

        /// `secret`: what both sides know. `channel`: who the two are.
        /// `session`: made for this one exchange, known to both.
        init(secret: Data, channel: Data, session: Data,
             scalar: Curve25519.KeyAgreement.PrivateKey = .init()) throws {
            self.scalar = scalar
            self.session = session
            point = try CPace.multiply(scalar, CPace.generator(secret: secret, channel: channel, session: session))
        }

        /// The key both sides get if their secret, channel and session were
        /// the same. `initiator` and `responder`: what was sent, and by
        /// which role, the same on both sides.
        func key(with peer: Data, initiator: (point: Data, role: Data), responder: (point: Data, role: Data)) throws -> Data {
            let shared = try CPace.multiply(scalar, peer)
            return Data(SHA512.hash(data: list(CPace.name + Data("_ISK".utf8), session, shared)
                                    + list(initiator.point, initiator.role) + list(responder.point, responder.role)))
        }
    }

    /// The point of the curve the secret stands for in this exchange.
    static func generator(secret: Data, channel: Data, session: Data) -> Data {
        // Zeros fill the first block, so that the time the hash takes does
        // not tell how long the secret is.
        let padding = max(0, hashBlock - 1 - withLength(secret).count - withLength(name).count)
        let text = list(name, secret, Data(count: padding), channel, session)
        return elligator2(Data(SHA512.hash(data: text).prefix(32)))
    }

    /// X25519. Throws for a point that would give a key known to all.
    static func multiply(_ scalar: Curve25519.KeyAgreement.PrivateKey, _ point: Data) throws -> Data {
        guard point.count == 32, let key = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: point),
              let shared = try? scalar.sharedSecretFromKeyAgreement(with: key) else { throw PairingError.invalidKey }
        let result = shared.withUnsafeBytes { Data($0) }
        guard result.contains(where: { $0 != 0 }) else { throw PairingError.invalidKey }
        return result
    }

    /// The parts, each after its length (`lv_cat`), so that no two lists
    /// make the same bytes.
    static func list(_ parts: Data...) -> Data {
        parts.reduce(into: Data()) { $0.append(withLength($1)) }
    }

    private static func withLength(_ part: Data) -> Data {
        var result = Data(), length = part.count
        repeat {
            result.append(UInt8(length & 0x7f) | (length > 0x7f ? 0x80 : 0))
            length >>= 7
        } while length > 0
        return result + part
    }

    /// Elligator 2 for Curve25519 (RFC 9380, 6.7.1), as far as CPace needs
    /// it: the u coordinate. The same steps whatever `bytes` are.
    private static func elligator2(_ bytes: Data) -> Data {
        let a = Field25519(486_662), r = Field25519(bytes)
        // v = -A / (1 + 2r²)
        let v = Field25519(0) - a * (Field25519(1) + Field25519(2) * r * r).inverse
        // On the curve if v³ + Av² + v is a square; -v - A is, if not.
        let square = (v * (v * (v + a) + Field25519(1))).isSquare
        return Field25519.choose(square, v, Field25519(0) - v - a).bytes
    }
}

/// A number modulo 2²⁵⁵ - 19, in five parts of 51 bits. Nothing here takes a
/// different time for different numbers.
private struct Field25519 {
    private var parts: (UInt64, UInt64, UInt64, UInt64, UInt64)
    private static let mask: UInt64 = (1 << 51) - 1

    init(_ small: UInt64) { parts = (small, 0, 0, 0, 0) }

    /// 32 bytes, the lowest first; the top bit is ignored.
    init(_ bytes: Data) {
        let words = (0..<4).map { word in
            (0..<8).reduce(UInt64(0)) { $0 | UInt64(bytes[bytes.startIndex + word * 8 + $1]) << (8 * UInt64($1)) }
        }
        let mask = Self.mask
        parts = (words[0] & mask,
                 (words[0] >> 51 | words[1] << 13) & mask,
                 (words[1] >> 38 | words[2] << 26) & mask,
                 (words[2] >> 25 | words[3] << 39) & mask,
                 (words[3] >> 12) & mask)
    }

    private init(carrying wide: (UInt128, UInt128, UInt128, UInt128, UInt128)) {
        let mask = UInt128(Self.mask)
        var (a, b, c, d, e) = wide
        b += a >> 51; a &= mask
        c += b >> 51; b &= mask
        d += c >> 51; c &= mask
        e += d >> 51; d &= mask
        a += (e >> 51) * 19; e &= mask
        b += a >> 51; a &= mask
        parts = (UInt64(a), UInt64(b), UInt64(c), UInt64(d), UInt64(e))
    }

    static func + (l: Self, r: Self) -> Self {
        Self(carrying: (UInt128(l.parts.0 + r.parts.0), UInt128(l.parts.1 + r.parts.1), UInt128(l.parts.2 + r.parts.2),
                        UInt128(l.parts.3 + r.parts.3), UInt128(l.parts.4 + r.parts.4)))
    }

    static func - (l: Self, r: Self) -> Self {
        // Four times the modulus first, so that no part goes below zero.
        let first = (mask - 18) << 2, rest = mask << 2
        return Self(carrying: (UInt128(l.parts.0 + first - r.parts.0), UInt128(l.parts.1 + rest - r.parts.1),
                               UInt128(l.parts.2 + rest - r.parts.2), UInt128(l.parts.3 + rest - r.parts.3),
                               UInt128(l.parts.4 + rest - r.parts.4)))
    }

    static func * (l: Self, r: Self) -> Self {
        func product(_ x: UInt64, _ y: UInt64) -> UInt128 { UInt128(x) * UInt128(y) }
        let (a0, a1, a2, a3, a4) = l.parts, (b0, b1, b2, b3, b4) = r.parts
        // What passes 2²⁵⁵ comes back in at the bottom, times 19.
        let (c1, c2, c3, c4) = (b1 * 19, b2 * 19, b3 * 19, b4 * 19)
        var wide: (UInt128, UInt128, UInt128, UInt128, UInt128)
        wide.0 = product(a0, b0) + product(a1, c4) + product(a2, c3) + product(a3, c2) + product(a4, c1)
        wide.1 = product(a0, b1) + product(a1, b0) + product(a2, c4) + product(a3, c3) + product(a4, c2)
        wide.2 = product(a0, b2) + product(a1, b1) + product(a2, b0) + product(a3, c4) + product(a4, c3)
        wide.3 = product(a0, b3) + product(a1, b2) + product(a2, b1) + product(a3, b0) + product(a4, c4)
        wide.4 = product(a0, b4) + product(a1, b3) + product(a2, b2) + product(a3, b1) + product(a4, b0)
        return Self(carrying: wide)
    }

    /// To the power of a number the same for everyone, the highest byte first.
    private func power(_ exponent: [UInt8]) -> Self {
        var result = Self(1)
        for byte in exponent {
            for bit in (0..<8).reversed() {
                result = result * result
                if byte >> UInt8(bit) & 1 == 1 { result = result * self }
            }
        }
        return result
    }

    /// 1/x: x to the power of p - 2.
    var inverse: Self { power([0x7f] + [UInt8](repeating: 0xff, count: 30) + [0xeb]) }

    /// Whether x is a square: x to the power of (p - 1)/2 is 1.
    var isSquare: Bool {
        let result = power([0x3f] + [UInt8](repeating: 0xff, count: 30) + [0xf6]).bytes
        return result.dropFirst().reduce(result[0] ^ 1, |) == 0
    }

    static func choose(_ first: Bool, _ a: Self, _ b: Self) -> Self {
        let keep = UInt64(0) &- (first ? 1 : 0)
        func pick(_ x: UInt64, _ y: UInt64) -> UInt64 { x & keep | y & ~keep }
        var result = a
        result.parts = (pick(a.parts.0, b.parts.0), pick(a.parts.1, b.parts.1), pick(a.parts.2, b.parts.2),
                        pick(a.parts.3, b.parts.3), pick(a.parts.4, b.parts.4))
        return result
    }

    /// The number itself, below the modulus, in 32 bytes, the lowest first.
    var bytes: Data {
        var n = (Self(carrying: (UInt128(parts.0), UInt128(parts.1), UInt128(parts.2), UInt128(parts.3), UInt128(parts.4)))).parts
        // One more modulus fits if adding 19 passes 2²⁵⁵.
        var over = (n.0 + 19) >> 51
        over = (n.1 + over) >> 51
        over = (n.2 + over) >> 51
        over = (n.3 + over) >> 51
        over = (n.4 + over) >> 51
        n.0 += 19 * over
        n.1 += n.0 >> 51; n.0 &= Self.mask
        n.2 += n.1 >> 51; n.1 &= Self.mask
        n.3 += n.2 >> 51; n.2 &= Self.mask
        n.4 += n.3 >> 51; n.3 &= Self.mask
        n.4 &= Self.mask
        let words = [n.0 | n.1 << 51, n.1 >> 13 | n.2 << 38, n.2 >> 26 | n.3 << 25, n.3 >> 39 | n.4 << 12]
        return words.reduce(into: Data()) { data, word in
            for byte in 0..<8 { data.append(UInt8(truncatingIfNeeded: word >> (8 * UInt64(byte)))) }
        }
    }
}
