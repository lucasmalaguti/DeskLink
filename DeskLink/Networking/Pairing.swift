import CryptoKit
import Foundation

/// The first connection: both Macs prove that they know the code on the main Mac's screen,
/// and the companion receives the key of every later connection. The steps are
/// start → reply → confirmation → result, one try per connection.
///
/// The companion proves it first. The main Mac answers a wrong code with a refusal and
/// nothing else, so that each guess costs one of the few tries which it allows.
enum Pairing {
    /// Known to everyone: it only lets a pairing share the port of the sessions, whose own
    /// key is secret. Nothing in a pairing relies on this layer of TLS.
    static let transportKey = Data(SHA256.hash(data: Data("DeskLink pairing transport".utf8)))
    private static let channel = Data("DeskLink pairing".utf8)

    struct Start: Codable {
        var protocolVersion = AppConstants.protocolVersion
        let companionID: String
        let session: Data
        let share: Data
    }
    struct Reply: Codable {
        let mainMacID: String
        let share: Data
    }
    struct Confirmation: Codable {
        let tag: Data
    }
    struct Result: Codable {
        let tag: Data
        let sealedKey: Data
    }
    /// A reason and not a text: whoever answers hasn't proven anything yet.
    enum Refusal: String, Codable {
        case wrongCode, paused, busy, incompatible
    }

    final class Companion {
        let start: Start
        private let code: Data
        private var scalar: Data?
        private var keys: Keys?
        private var mainMacID = ""

        init(code: String, id: String) throws {
            self.code = Data(code.utf8)
            let scalar = Pairing.random(32), session = Pairing.random(16)
            self.scalar = scalar
            start = Start(companionID: id, session: session, share: try CPace.multiply(
                scalar, CPace.generator(code: self.code, channel: Pairing.channel, session: session)))
        }

        func confirm(_ reply: Reply) throws -> Confirmation {
            guard let scalar else { throw CPace.InvalidShare() }
            self.scalar = nil
            let keys = try Keys(start: start, reply: reply, shared: CPace.multiply(scalar, reply.share))
            self.keys = keys
            mainMacID = reply.mainMacID
            return Confirmation(tag: keys.companionTag)
        }

        /// The key for later connections, once the main Mac has proven that it knows the code.
        func finish(_ result: Result) throws -> (key: Data, mainMacID: String) {
            guard let keys, keys.isMainMacTag(result.tag) else { throw CPace.InvalidShare() }
            self.keys = nil
            let key = try AES.GCM.open(AES.GCM.SealedBox(combined: result.sealedKey), using: keys.delivery)
            guard key.count == 32 else { throw CPace.InvalidShare() }
            return (key, mainMacID)
        }
    }

    struct MainMac {
        let code: String
        let reply: Reply
        private let keys: Keys

        init(code: String, id: String, start: Start) throws {
            guard start.session.count == 16, start.share.count == 32 else { throw CPace.InvalidShare() }
            let scalar = Pairing.random(32)
            let reply = Reply(mainMacID: id, share: try CPace.multiply(
                scalar, CPace.generator(code: Data(code.utf8), channel: Pairing.channel, session: start.session)))
            self.code = code
            self.reply = reply
            keys = try Keys(start: start, reply: reply, shared: CPace.multiply(scalar, start.share))
        }

        func accepts(_ confirmation: Confirmation) -> Bool { keys.isCompanionTag(confirmation.tag) }

        /// Only after `accepts`.
        func result(delivering key: Data) throws -> Result {
            guard let sealed = try AES.GCM.seal(key, using: keys.delivery).combined else { throw CPace.InvalidShare() }
            return Result(tag: keys.mainMacTag, sealedKey: sealed)
        }
    }

    private struct Keys {
        let delivery: SymmetricKey
        private let confirmation: SymmetricKey
        private let companion: Data
        private let mainMac: Data

        init(start: Start, reply: Reply, shared: Data) throws {
            // The roles are part of what is confirmed: a message sent back to its author is no proof.
            companion = CPace.joined(start.share, CPace.joined(Data("companion".utf8), Data(start.companionID.utf8)))
            mainMac = CPace.joined(reply.share, CPace.joined(Data("main".utf8), Data(reply.mainMacID.utf8)))
            let key = CPace.sessionKey(session: start.session, shared: shared, initiator: companion, responder: mainMac)
            confirmation = CPace.confirmationKey(session: start.session, sessionKey: key)
            delivery = HKDF<SHA512>.deriveKey(inputKeyMaterial: SymmetricKey(data: key), salt: start.session,
                                              info: Data("DeskLink key delivery".utf8), outputByteCount: 32)
        }

        var companionTag: Data { Data(HMAC<SHA512>.authenticationCode(for: companion, using: confirmation)) }
        var mainMacTag: Data { Data(HMAC<SHA512>.authenticationCode(for: mainMac, using: confirmation)) }
        func isCompanionTag(_ tag: Data) -> Bool {
            HMAC<SHA512>.isValidAuthenticationCode(tag, authenticating: companion, using: confirmation)
        }
        func isMainMacTag(_ tag: Data) -> Bool {
            HMAC<SHA512>.isValidAuthenticationCode(tag, authenticating: mainMac, using: confirmation)
        }
    }

    private static func random(_ count: Int) -> Data {
        var generator = SystemRandomNumberGenerator()
        return Data((0..<count).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
    }
}
