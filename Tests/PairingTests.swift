import CryptoKit
import Foundation

private func bytes(_ hex: String) -> Data {
    let digits = Array(hex.filter(\.isHexDigit))
    return Data(stride(from: 0, to: digits.count, by: 2).map { UInt8(String(digits[$0...$0 + 1]), radix: 16)! })
}

private func fails(_ work: () throws -> Void) -> Bool {
    do { try work(); return false } catch { return true }
}

func runPairingTests() {
    // draft-irtf-cfrg-cpace-21, appendix B.1: X25519 and SHA-512.
    let session = bytes("7e4b4791d6a8ef019b936c79fb7f2c57")
    let generator = CPace.generator(code: Data("Password".utf8), channel: CPace.joined(Data("A_initiator".utf8), Data("B_responder".utf8)), session: session)
    check(generator == bytes("d04bf6d41f6a289632a2e929fa29bebd51092512a7829fdde7d314b62f05a73f"), "CPace: the published generator")
    let ya = bytes("21b4f4bd9e64ed355c3eb676a28ebedaf6d8f17bdc365995b319097153044080")
    let yb = bytes("848b0779ff415f0af4ea14df9dd1d3c29ac41d836c7808896c4eba19c51ac40a")
    let shareA = try! CPace.multiply(ya, generator), shareB = try! CPace.multiply(yb, generator)
    check(shareA == bytes("1d13c89278cdadd826f6d8d7f887701430f8380ddc17611cdd6dc989ce0c9f32")
          && shareB == bytes("248cccf6d5cdc3646f0ad593f9e6cef4e69d4945f8372e623512ecea32185623"), "CPace: the published messages")
    let shared = try! CPace.multiply(ya, shareB)
    check(shared == bytes("5b067effbdc0b2a0e1d907b21ebb25cfedb96a852179a847c37e43ee71322c6b")
          && shared == (try! CPace.multiply(yb, shareA)), "CPace: the published secret point")
    check(CPace.sessionKey(session: session, shared: shared, initiator: CPace.joined(shareA, Data("ADa".utf8)), responder: CPace.joined(shareB, Data("ADb".utf8)))
          == bytes("6e19b875f7a561d6b3ca3dbb9ef42ac55de3e717881018204b8922b4d5e53bb2aa82c300bea7b65d2b671da71922ddf6472301b79bc270adfa8bf413285f2263"),
          "CPace: the published session key")
    check(CPace.joined(Data("1234".utf8), Data("5".utf8), Data(), Data("678".utf8)) == bytes("043132333401350003363738")
          && CPace.joined(Data(count: 128)).prefix(3) == bytes("800100"), "CPace: the published length encoding")
    // Values from an independent implementation with large integers, at the edges of the field.
    let p = "ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff7f"
    for (seed, point) in [("01" + String(repeating: "00", count: 31), "9cdb52" + String(repeating: "55", count: 29)),
                          ("ec" + p, "9cdb52" + String(repeating: "55", count: 29)),
                          ("02" + String(repeating: "00", count: 31), "b349328ee3388ee3388ee3388ee3388ee3388ee3388ee3388ee3388ee3388e63"),
                          ("ff" + p, "1e5942dd97c756040d27755f1e5b11349cd47d796c45d07052f7e5b11541c349"),
                          (String(repeating: "ff", count: 32), "1e5942dd97c756040d27755f1e5b11349cd47d796c45d07052f7e5b11541c349")] {
        check(Field25519.elligator2(bytes(seed)) == bytes(point), "Elligator 2 at \(seed.prefix(4))…")
    }
    let weak = ["00" + String(repeating: "00", count: 31), "01" + String(repeating: "00", count: 31),
                "e0eb7a7c3b41b8ae1656e3faf19fc46ada098deb9c32b1fd866205165f49b800",
                "5f9c95bca3508c24b1d0b1559c83ef5b04445cc4581c8e86d8224eddd09f1157", "ec" + p, "ed" + p, "ee" + p].map(bytes)
    let weakOrMarked = weak + weak.map { point in var other = point; other[31] |= 0x80; return other }
    check(weakOrMarked.allSatisfy { point in fails { _ = try CPace.multiply(ya, point) } }, "Points which reveal nothing about the code are refused")
    check(fails { _ = try CPace.multiply(ya, shareB.dropLast()) } && fails { _ = try CPace.multiply(Data(), shareB) }, "Shares of another size are refused")

    let key = Data((0..<32).map { UInt8($0) })
    let companion = try! Pairing.Companion(code: "482913", id: "laptop")
    let mainMac = try! Pairing.MainMac(code: "482913", id: "desktop", start: companion.start)
    let confirmation = try! companion.confirm(mainMac.reply)
    check(mainMac.accepts(confirmation), "The right code is accepted")
    let result = try! mainMac.result(delivering: key)
    check(!result.sealedKey.contains(key) && result.sealedKey.range(of: key) == nil, "The key never travels in the clear")
    let received = try! companion.finish(result)
    check(received.key == key && received.mainMacID == "desktop", "Both Macs end with the same key and identity")
    check(fails { _ = try companion.confirm(mainMac.reply) } && fails { _ = try companion.finish(result) }, "An exchange can't be used twice")

    let other = try! Pairing.Companion(code: "482913", id: "laptop")
    check(other.start.share != companion.start.share && other.start.session != companion.start.session, "Nothing repeats between two pairings with the same code")
    // Someone recorded the whole exchange and learns the code later.
    _ = try! other.confirm(mainMac.reply)
    check(fails { _ = try other.finish(result) }, "A recorded pairing stays closed even to someone who knows the code")
    let later = try! Pairing.MainMac(code: "482913", id: "desktop", start: companion.start)
    check(!later.accepts(confirmation), "A recorded confirmation is worthless in another exchange")

    let wrong = try! Pairing.Companion(code: "482914", id: "laptop")
    let judge = try! Pairing.MainMac(code: "482913", id: "desktop", start: wrong.start)
    check(!judge.accepts(try! wrong.confirm(judge.reply)), "A wrong code is refused")
    check(fails { _ = try wrong.finish(judge.result(delivering: key)) }, "and would not open the key")

    // Someone in the middle changes one thing at a time.
    func attempt(_ reply: (Pairing.Reply) -> Pairing.Reply = { $0 }, start: (Pairing.Start) -> Pairing.Start = { $0 },
                 result: (Pairing.Result) -> Pairing.Result = { $0 }) -> Bool {
        do {
            let companion = try Pairing.Companion(code: "000000", id: "laptop")
            let mainMac = try Pairing.MainMac(code: "000000", id: "desktop", start: start(companion.start))
            guard mainMac.accepts(try companion.confirm(reply(mainMac.reply))) else { return false }
            return try companion.finish(result(mainMac.result(delivering: key))).key == key
        } catch { return false }
    }
    func flipped(_ data: Data) -> Data { var data = data; data[data.startIndex + 3] ^= 1; return data }
    check(attempt(), "The untouched exchange works")
    check(!attempt(start: { Pairing.Start(companionID: "intruder", session: $0.session, share: $0.share) }), "Another companion's name is noticed")
    check(!attempt(start: { Pairing.Start(companionID: $0.companionID, session: flipped($0.session), share: $0.share) }), "Another session is noticed")
    check(!attempt(start: { Pairing.Start(companionID: $0.companionID, session: $0.session, share: flipped($0.share)) }), "Another share from the companion is noticed")
    check(!attempt({ Pairing.Reply(mainMacID: "intruder", share: $0.share) }), "Another main Mac's name is noticed")
    check(!attempt({ Pairing.Reply(mainMacID: $0.mainMacID, share: flipped($0.share)) }), "Another share from the main Mac is noticed")
    check(!attempt(result: { Pairing.Result(tag: flipped($0.tag), sealedKey: $0.sealedKey) }), "A false proof from the main Mac is noticed")
    check(!attempt(result: { Pairing.Result(tag: $0.tag, sealedKey: flipped($0.sealedKey)) }), "A changed key is noticed")
    check(!attempt(result: { Pairing.Result(tag: Data(), sealedKey: $0.sealedKey) }), "A missing proof is noticed")
    check(fails { _ = try Pairing.MainMac(code: "000000", id: "desktop", start: Pairing.Start(companionID: "laptop", session: Data(), share: shareA)) }
          && fails { _ = try Pairing.MainMac(code: "000000", id: "desktop", start: Pairing.Start(companionID: "laptop", session: session, share: weak[1])) },
          "Invalid first messages are refused")

    // A mirror has the same share, and so the same secret, but not the same role.
    let mirrored = try! Pairing.Companion(code: "482913", id: "laptop")
    let proof = try! mirrored.confirm(Pairing.Reply(mainMacID: "laptop", share: mirrored.start.share))
    do {
        _ = try mirrored.finish(Pairing.Result(tag: proof.tag, sealedKey: result.sealedKey))
        check(false, "A mirror was accepted")
    } catch { check(error is CPace.InvalidShare, "A companion's own proof, sent back to it, proves nothing") }
    check((try? JSONDecoder.deskLink.decode(Pairing.Start.self, from: JSONEncoder.deskLink.encode(companion.start)))?.share == companion.start.share,
          "Messages survive the network's encoding")
    // Refused before Keychain is touched, which these tests never do.
    check([["another": Data(count: 32)], ["receiver": Data(count: 31)], ["client.x": Data()]].allSatisfy { !PairingStore.keep($0) },
          "An update can hand over only pairing keys")
}
