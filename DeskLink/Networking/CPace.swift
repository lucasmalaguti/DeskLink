import CryptoKit
import Foundation

/// CPace turns a short code which both Macs know into a strong key. Someone who records the
/// exchange can't test codes against it, and someone who takes part in it tests only one.
///
/// draft-irtf-cfrg-cpace-21, suite CPACE-X25519-SHA512, initiator and responder. The curve is
/// CryptoKit's; only the map from the code to a point (Elligator 2) is here. Checked against
/// the vectors of the draft in Tests/PairingTests.swift.
enum CPace {
    /// The other side sent something which can't belong to an honest exchange.
    struct InvalidShare: Error {}

    private static let domain = Data("CPace255".utf8)
    private static let hashBlock = 128

    /// Each part after its own length (LEB128), so that no two lists look the same.
    static func joined(_ parts: Data...) -> Data {
        var result = Data()
        for part in parts {
            var length = part.count
            while length >= 128 { result.append(UInt8(length & 0x7f) | 0x80); length >>= 7 }
            result.append(UInt8(length))
            result.append(part)
        }
        return result
    }

    static func generator(code: Data, channel: Data, session: Data) -> Data {
        // The code fills the first block of the hash alone, whatever its length.
        let padding = max(0, hashBlock - 1 - joined(code).count - joined(domain).count)
        let text = joined(domain, code, Data(count: padding), channel, session)
        return Field25519.elligator2(Data(SHA512.hash(data: text).prefix(32)))
    }

    static func multiply(_ scalar: Data, _ point: Data) throws -> Data {
        guard scalar.count == 32, point.count == 32,
              let secret = try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: scalar),
              let other = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: point),
              let shared = try? secret.sharedSecretFromKeyAgreement(with: other) else { throw InvalidShare() }
        let result = shared.withUnsafeBytes { Data($0) }
        // A point of low order gives the same result whatever the scalar: nothing secret is left.
        guard result.reduce(UInt8(0), |) != 0 else { throw InvalidShare() }
        return result
    }

    static func sessionKey(session: Data, shared: Data, initiator: Data, responder: Data) -> Data {
        Data(SHA512.hash(data: joined(domain + Data("_ISK".utf8), session, shared) + initiator + responder))
    }

    static func confirmationKey(session: Data, sessionKey: Data) -> SymmetricKey {
        SymmetricKey(data: Data(SHA512.hash(data: Data("CPaceMac".utf8) + session + sessionKey)))
    }
}

/// Numbers modulo 2^255 − 19 in sixteen limbs of 16 bits. The code is secret, so no branch
/// and no index depends on a value.
struct Field25519 {
    private var limbs = [Int64](repeating: 0, count: 16)

    init(_ value: Int64) { limbs[0] = value }

    /// Little-endian; the highest bit is ignored.
    init(bytes: Data) {
        let bytes = [UInt8](bytes)
        for index in 0..<16 { limbs[index] = Int64(bytes[2 * index]) | Int64(bytes[2 * index + 1]) << 8 }
        limbs[15] &= 0x7fff
    }

    /// The only representation below 2^255 − 19, little-endian.
    var bytes: Data {
        var value = self
        for _ in 0..<3 { value.carry() }
        for _ in 0..<2 {
            var less = value
            less.limbs[0] -= 0xffed
            for index in 1..<16 {
                less.limbs[index] -= (index == 15 ? 0x7fff : 0xffff) + ((less.limbs[index - 1] >> 16) & 1)
                less.limbs[index - 1] &= 0xffff
            }
            let borrowed = (less.limbs[15] >> 16) & 1
            less.limbs[15] &= 0xffff
            value = Self.select(less, value, first: 1 - borrowed)
        }
        return Data(value.limbs.flatMap { [UInt8($0 & 0xff), UInt8(($0 >> 8) & 0xff)] })
    }

    /// RFC 9380's map to curve25519, which keeps only the u coordinate.
    static func elligator2(_ seed: Data) -> Data {
        let a = Field25519(486_662), one = Field25519(1), r = Field25519(bytes: seed)
        let v = (Field25519(0) - a) * (one + Field25519(2) * r * r).inverse
        let isOnCurve = Int64((v * (v * v + a * v + one)).legendre.bytes[0] & 1) // 1, or −1, which is even.
        return select(v, Field25519(0) - v - a, first: isOnCurve).bytes
    }

    private var inverse: Field25519 { power(low: 0xeb, high: 0x7f) }   // 2^255 − 21
    private var legendre: Field25519 { power(low: 0xf6, high: 0x3f) }  // 2^254 − 10

    /// To an exponent whose bytes are all 0xff, except for the lowest and the highest.
    private func power(low: UInt8, high: UInt8) -> Field25519 {
        var result = Field25519(1)
        for index in (0..<32).reversed() {
            let byte = index == 0 ? low : index == 31 ? high : 0xff
            for bit in (0..<8).reversed() {
                result = result * result
                if (byte >> bit) & 1 == 1 { result = result * self }
            }
        }
        return result
    }

    private static func select(_ first: Field25519, _ second: Field25519, first chosen: Int64) -> Field25519 {
        var result = second
        for index in 0..<16 { result.limbs[index] ^= -chosen & (first.limbs[index] ^ second.limbs[index]) }
        return result
    }

    private mutating func carry() {
        for index in 0..<16 {
            let over = limbs[index] >> 16
            limbs[index] -= over << 16
            if index < 15 { limbs[index + 1] += over } else { limbs[0] += 38 * over }
        }
    }

    static func + (left: Field25519, right: Field25519) -> Field25519 {
        var result = left
        for index in 0..<16 { result.limbs[index] += right.limbs[index] }
        return result
    }

    static func - (left: Field25519, right: Field25519) -> Field25519 {
        var result = left
        for index in 0..<16 { result.limbs[index] -= right.limbs[index] }
        return result
    }

    static func * (left: Field25519, right: Field25519) -> Field25519 {
        var wide = [Int64](repeating: 0, count: 32)
        for i in 0..<16 { for j in 0..<16 { wide[i + j] += left.limbs[i] * right.limbs[j] } }
        var result = Field25519(0)
        for index in 0..<16 { result.limbs[index] = wide[index] + 38 * wide[index + 16] }
        result.carry()
        result.carry()
        return result
    }
}
