import Foundation

/// Every sync reply we serve encodes to strictly FEWER than this many bytes. Copied from Nbhd's
/// `SyncReplyCap`: ReTiCA sends a Link response as one unsplit Resource, and Python Reticulum cannot
/// take an unsplit transfer above ~1 MiB, so an uncapped reply would be refused and retried forever.
public let maxSyncResponseBytes = 1_000_000

/// The JSON encoding of a reply, keys sorted so it is deterministic.
public func encodeSyncReply(_ reply: SyncReply) -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    return (try? encoder.encode(reply)) ?? Data()
}

/// `reply` cut so that it encodes to strictly fewer than `maxBytes` bytes. A reply already under
/// the cap is returned unchanged.
///
/// Records come first: `blobs` (thumbnails sent along with the posts) never push a record out.
/// - When the reply fits without its blobs, every record and every other field is kept, and then
///   the longest PREFIX of `blobs` that still fits (nil when none does).
/// - Otherwise it is cut to its longest record PREFIX that fits, alone (the other fields are
///   dropped, as before blobs existed), and then the longest prefix of `blobs` that fits beside it.
///
/// The records left out are pulled next time (the requester's have-set grows by what it got); a
/// blob left out is fetched on its own. A first record that alone does not fit is never served; no
/// transport could carry it anyway.
public func capSyncReply(_ reply: SyncReply, maxBytes: Int = maxSyncResponseBytes) -> SyncReply {
    func fits(_ candidate: SyncReply) -> Bool { encodeSyncReply(candidate).count < maxBytes }
    if fits(reply) { return reply }

    var capped = reply
    capped.blobs = nil
    if !fits(capped) {
        func prefix(_ k: Int) -> SyncReply { SyncReply(records: Array(reply.records.prefix(k))) }
        var fitting = 0
        var tooBig = reply.records.count
        while tooBig - fitting > 1 {
            let mid = (fitting + tooBig) / 2
            if fits(prefix(mid)) { fitting = mid } else { tooBig = mid }
        }
        capped = prefix(fitting)
    }

    guard let blobs = reply.blobs, !blobs.isEmpty else { return capped }
    func with(_ k: Int) -> SyncReply {
        var candidate = capped
        candidate.blobs = k == 0 ? nil : Array(blobs.prefix(k))
        return candidate
    }
    var fitting = 0
    var tooBig = blobs.count + 1
    while tooBig - fitting > 1 {
        let mid = (fitting + tooBig) / 2
        if fits(with(mid)) { fitting = mid } else { tooBig = mid }
    }
    return with(fitting)
}
