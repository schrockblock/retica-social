import Foundation
import CryptoKit
import Testing
import ReTiCA
@testable import SocialNotify

/// A signed record built independently of SocialKernel (this test target cannot import it), the
/// way `SignedRecord` signs: preamble = key ‖ scope ‖ 0 ‖ kind ‖ 0 ‖ issuedAt(BE) ‖ canonical body.
private struct TestRecord: Codable {
    struct Body: Codable { var text: String }
    var id: String
    var author: String
    var authorPublicKey: Data
    var scope: String
    var kind: String
    var issuedAt: UInt64
    var body: Body
    var signature: Data
}

private func canonical<T: Encodable>(_ value: T) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    return try encoder.encode(value)
}

private func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }

private func signedRecordJSON(text: String, by identity: Identity, scope: String = "c:" + String(repeating: "ab", count: 16),
                              kind: String = "post", issuedAt: UInt64 = 1_764_547_200_000) throws -> Data {
    let body = TestRecord.Body(text: text)
    var preamble = identity.publicKey
    preamble.append(contentsOf: Array(scope.utf8)); preamble.append(0)
    preamble.append(contentsOf: Array(kind.utf8)); preamble.append(0)
    for shift in stride(from: 56, through: 0, by: -8) { preamble.append(UInt8(truncatingIfNeeded: issuedAt >> UInt64(shift))) }
    preamble.append(try canonical(body))
    let record = TestRecord(
        id: hex(Data(SHA256.hash(data: preamble))), author: hex(identity.hash), authorPublicKey: identity.publicKey,
        scope: scope, kind: kind, issuedAt: issuedAt, body: body, signature: identity.sign(preamble))
    return try canonical(record)
}

@Suite struct SyncPacketTests {
    let author = Identity()
    let recipient = SocialSyncDestination.hash(forIdentityHash: Identity().hash)

    @Test func maxPlaintextIsOneEncryptedPacket() {
        #expect(SyncPacket.maxPlaintext == Packet.encryptedMDU)
    }

    @Test func inlineRoundTripsAndTheRebuiltRecordVerifies() throws {
        let json = try signedRecordJSON(text: "hello, hill street", by: author)
        let packet = try #require(SyncPacket.inline(recordJSON: json).encoded(signingWith: author.sign, recipientSyncHash: recipient))
        let decoded = SyncPacket.decode(packet, mySyncHash: recipient, senderKey: { _ in nil })
        // The rebuilt JSON is byte-identical to the canonical record the author signed.
        #expect(decoded == .inline(recordJSON: json))
    }

    @Test func inlineWithABrokenSignatureDoesNotDecode() throws {
        let json = try signedRecordJSON(text: "hello", by: author)
        var packet = try #require(SyncPacket.inline(recordJSON: json).encoded(signingWith: author.sign, recipientSyncHash: recipient))
        packet[packet.count - 1] ^= 0x01        // last byte of the record signature
        #expect(SyncPacket.decode(packet, mySyncHash: recipient, senderKey: { _ in nil }) == nil)
    }

    @Test func inlineOfAForgedRecordDoesNotEncode() throws {
        let json = try signedRecordJSON(text: "hello", by: author)
        let forged = Data(String(decoding: json, as: UTF8.self).replacingOccurrences(of: "hello", with: "jello").utf8)
        #expect(SyncPacket.inline(recordJSON: forged).encoded(signingWith: author.sign, recipientSyncHash: recipient) == nil)
    }

    /// Bodies built one byte apart land exactly on each side of 383.
    @Test func inlineFitsAt383AndNotAt384() throws {
        var largestFitting: (length: Int, size: Int)?
        var firstRefused: Int?
        for length in 1...300 {
            let json = try signedRecordJSON(text: String(repeating: "x", count: length), by: author)
            if let packet = SyncPacket.inline(recordJSON: json).encoded(signingWith: author.sign, recipientSyncHash: recipient) {
                largestFitting = (length, packet.count)
            } else if firstRefused == nil {
                firstRefused = length
            }
        }
        let fit = try #require(largestFitting)
        #expect(fit.size == 383)
        #expect(firstRefused == fit.length + 1)
    }

    @Test func nudgeRoundTrips() throws {
        let nudge = SyncPacket.nudge(scopeWire: "c:" + String(repeating: "cd", count: 16),
                                     recordID: Data(repeating: 7, count: 32), sender: author.hash, kind: "post")
        let packet = try #require(nudge.encoded(signingWith: author.sign, recipientSyncHash: recipient))
        #expect(packet.count <= SyncPacket.maxPlaintext)
        let decoded = SyncPacket.decode(packet, mySyncHash: recipient,
                                        senderKey: { $0 == author.hash ? author.publicKey : nil })
        #expect(decoded == nudge)
    }

    @Test func nudgeReplayedToSomeoneElseDoesNotDecode() throws {
        let nudge = SyncPacket.nudge(scopeWire: "c:" + String(repeating: "cd", count: 16),
                                     recordID: Data(repeating: 7, count: 32), sender: author.hash, kind: "post")
        let packet = try #require(nudge.encoded(signingWith: author.sign, recipientSyncHash: recipient))
        let someoneElse = SocialSyncDestination.hash(forIdentityHash: Identity().hash)
        #expect(SyncPacket.decode(packet, mySyncHash: someoneElse, senderKey: { _ in author.publicKey }) == nil)
    }

    @Test func nudgeWithAnyFlippedByteDoesNotDecode() throws {
        let nudge = SyncPacket.nudge(scopeWire: "c:" + String(repeating: "cd", count: 16),
                                     recordID: Data(repeating: 7, count: 32), sender: author.hash, kind: "post")
        let packet = try #require(nudge.encoded(signingWith: author.sign, recipientSyncHash: recipient))
        for index in packet.indices {
            var flipped = packet
            flipped[index] ^= 0x01
            #expect(SyncPacket.decode(flipped, mySyncHash: recipient, senderKey: { _ in author.publicKey }) == nil,
                    "byte \(index)")
        }
    }

    @Test func nudgeFromAnUnknownSenderDoesNotDecode() throws {
        let nudge = SyncPacket.nudge(scopeWire: "c:" + String(repeating: "cd", count: 16),
                                     recordID: Data(repeating: 7, count: 32), sender: author.hash, kind: "post")
        let packet = try #require(nudge.encoded(signingWith: author.sign, recipientSyncHash: recipient))
        #expect(SyncPacket.decode(packet, mySyncHash: recipient, senderKey: { _ in nil }) == nil)
        // A key that does not hash to the claimed sender.
        #expect(SyncPacket.decode(packet, mySyncHash: recipient, senderKey: { _ in Identity().publicKey }) == nil)
    }

    @Test func unknownVersionOrTypeDoesNotDecode() throws {
        let json = try signedRecordJSON(text: "hello", by: author)
        let packet = try #require(SyncPacket.inline(recordJSON: json).encoded(signingWith: author.sign, recipientSyncHash: recipient))
        var v2 = packet; v2[0] = 0x02
        var type9 = packet; type9[1] = 0x09
        #expect(SyncPacket.decode(v2, mySyncHash: recipient, senderKey: { _ in nil }) == nil)
        #expect(SyncPacket.decode(type9, mySyncHash: recipient, senderKey: { _ in nil }) == nil)
        #expect(SyncPacket.decode(Data(), mySyncHash: recipient, senderKey: { _ in nil }) == nil)
    }
}
