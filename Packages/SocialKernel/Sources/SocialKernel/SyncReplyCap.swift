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

/// `reply` cut to its longest record PREFIX that encodes to strictly fewer than `maxBytes` bytes. A
/// reply already under the cap is returned unchanged. The records left out are pulled next time
/// (the requester's have-set grows by what it got). A first record that alone does not fit is never
/// served; no transport could carry it anyway.
public func capSyncReply(_ reply: SyncReply, maxBytes: Int = maxSyncResponseBytes) -> SyncReply {
    if encodeSyncReply(reply).count < maxBytes { return reply }
    func prefix(_ k: Int) -> SyncReply { SyncReply(records: Array(reply.records.prefix(k))) }
    var fits = 0
    var tooBig = reply.records.count
    while tooBig - fits > 1 {
        let mid = (fits + tooBig) / 2
        if encodeSyncReply(prefix(mid)).count < maxBytes { fits = mid } else { tooBig = mid }
    }
    return prefix(fits)
}
