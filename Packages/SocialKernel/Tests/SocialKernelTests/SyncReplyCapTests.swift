import Foundation
import Testing
@testable import SocialKernel

/// `capSyncReply` with thumbnails beside the records.
///
/// Promise: "A reply always fits; a thumbnail never costs me a record."
///
/// Three records of the same size and five blobs of the same size; `R` is the encoded size with the
/// records alone, `R+k` with the first k blobs.
///
/// | cap (strictly above the encoding to fit) | records | blobs kept      | test |
/// |------------------------------------------|---------|-----------------|------|
/// | above everything                         | 3       | 5 (unchanged)   | aReplyUnderTheCapIsUnchanged |
/// | R+2 + 1 (two blobs just fit)             | 3       | the first 2     | recordsFirstThenAsManyBlobsAsFit |
/// | R+2 (two blobs are one byte too many)    | 3       | the first 1     | recordsFirstThenAsManyBlobsAsFit |
/// | R + 1 (the records just fit)             | 3       | none (nil)      | blobsNeverPushOutARecord |
/// | R (the records are one byte too many)    | 2       | none            | blobsNeverPushOutARecord |
/// | records fit, with `nextMember` set       | 3       | prefix; `nextMember` kept | otherFieldsAreKeptWhenTheRecordsFit |
/// | no blobs at all, too many records        | prefix  | nil, as before blobs existed | aReplyWithoutBlobsIsCutAsBefore |
@Suite struct SyncReplyCapTests {
    let records = (0..<3).map { Data(repeating: UInt8(0x10 + $0), count: 300) }
    let blobs = (0..<5).map { Data(repeating: UInt8(0x80 + $0), count: 900) }

    func size(records k: Int, blobs b: Int) -> Int {
        encodeSyncReply(SyncReply(records: Array(records.prefix(k)), blobs: b == 0 ? nil : Array(blobs.prefix(b)))).count
    }

    @Test func aReplyUnderTheCapIsUnchanged() {
        let reply = SyncReply(records: records, blobs: blobs)
        #expect(capSyncReply(reply, maxBytes: size(records: 3, blobs: 5) + 1) == reply)
        #expect(capSyncReply(reply) == reply)
    }

    @Test func recordsFirstThenAsManyBlobsAsFit() {
        let reply = SyncReply(records: records, blobs: blobs)
        let twoFit = capSyncReply(reply, maxBytes: size(records: 3, blobs: 2) + 1)
        #expect(twoFit.records == records)
        #expect(twoFit.blobs == Array(blobs.prefix(2)))
        #expect(encodeSyncReply(twoFit).count < size(records: 3, blobs: 2) + 1)

        // One byte less room: the second blob no longer fits.
        let oneFits = capSyncReply(reply, maxBytes: size(records: 3, blobs: 2))
        #expect(oneFits.records == records)
        #expect(oneFits.blobs == Array(blobs.prefix(1)))
    }

    @Test func blobsNeverPushOutARecord() {
        let reply = SyncReply(records: records, blobs: blobs)
        let recordsOnly = capSyncReply(reply, maxBytes: size(records: 3, blobs: 0) + 1)
        #expect(recordsOnly.records == records)
        #expect(recordsOnly.blobs == nil)
        #expect(!String(decoding: encodeSyncReply(recordsOnly), as: UTF8.self).contains("blobs"))

        // The records alone are one byte too many: a record goes, and still no blob takes its place
        // (a blob is larger than the room a record leaves).
        let cut = capSyncReply(reply, maxBytes: size(records: 3, blobs: 0))
        #expect(cut.records == Array(records.prefix(2)))
        #expect(cut.blobs == nil)
        #expect(encodeSyncReply(cut).count < size(records: 3, blobs: 0))
    }

    @Test func otherFieldsAreKeptWhenTheRecordsFit() {
        let next = IdentityHash(unchecked: Data(repeating: 5, count: 16))
        let reply = SyncReply(records: records, nextMember: next, blobs: blobs)
        let withNext = encodeSyncReply(SyncReply(records: records, nextMember: next, blobs: Array(blobs.prefix(1)))).count
        let capped = capSyncReply(reply, maxBytes: withNext + 1)
        #expect(capped.records == records)
        #expect(capped.nextMember == next)
        #expect(capped.blobs == Array(blobs.prefix(1)))
    }

    @Test func aReplyWithoutBlobsIsCutAsBefore() {
        let reply = SyncReply(records: records)
        #expect(capSyncReply(reply, maxBytes: size(records: 2, blobs: 0) + 1) == SyncReply(records: Array(records.prefix(2))))
        #expect(capSyncReply(reply, maxBytes: size(records: 2, blobs: 0)) == SyncReply(records: Array(records.prefix(1))))
        #expect(capSyncReply(reply, maxBytes: 5) == SyncReply(records: []))
    }
}
