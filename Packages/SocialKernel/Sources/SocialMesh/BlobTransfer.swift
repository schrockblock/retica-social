import Foundation
import CryptoKit
import ReTiCA
import ReTiCANode
import ReTiCATransport
import SocialKernel

/// The blob-fetch wire protocol (photos), on the existing `reticasocial.sync` destination. Copied
/// from Nbhd's `NbhdMesh/BlobTransfer.swift`, with the request and reply as plain MessagePack:
///
/// 1. The requester opens a Link to the peer's `reticasocial.sync`, identifies, and sends a request
///    on `path` whose data is msgpack `[bin blob(32), bin record(32)]`: the blob it wants and the
///    record that refers to it.
/// 2. The server answers msgpack `uint`: `0` refused (not held, not allowed, retracted: one answer,
///    so a refusal reveals nothing), `1` busy, anything larger the blob's size in bytes (a real blob
///    is never under 2 bytes). After a size it sends the bytes as a Resource on the SAME link.
/// 3. The requester awaits that Resource (no-progress timeout), closes the link and checks the hash.
///
/// The server takes the request as a raw `requestReceived` (no handler is registered for `path`),
/// so it knows the link the request came on and sends the Resource there.
enum BlobWire {
    static let path = "reticasocial/blob"
    /// How long a fetch waits with no Resource activity on its link before giving up (Nbhd's).
    static let idleTimeout: Double = 60
    /// What one Resource segment may carry on the wire beyond its share of the blob (the link's own
    /// Token encryption and framing), so the running-byte bound never trips on an honest transfer.
    static let segmentOverhead = 1_024
    /// The reply for a refusal and for busy; every larger value is a size.
    static let refused: UInt64 = 0
    static let busy: UInt64 = 1
    /// The smallest blob that can be offered.
    static let minimumSize = 2

    static func encodeRequest(blob: BlobID, record: RecordID) -> Data {
        MsgPack.encode(.array([.bin(blob), .bin(record.bytes)]))
    }

    /// nil unless `data` is msgpack `[bin(32), bin(32)]`.
    static func decodeRequest(_ data: Data) -> (blob: BlobID, record: RecordID)? {
        guard case let .array(items)? = MsgPack.decodeValue(data), items.count == 2,
              case let .bin(blob) = items[0], blob.count == 32,
              case let .bin(recordBytes) = items[1], let record = RecordID(recordBytes)
        else { return nil }
        return (blob, record)
    }

    static func encodeReply(_ value: UInt64) -> Data { MsgPack.encode(.uint(value)) }

    /// The size a blob reply offers, or why the fetch ends there: `.notHeld` for a refusal or
    /// anything malformed, `.busy`, `.tooLarge` for an offer over `maxBytes` (the Resource is then
    /// never awaited).
    static func size(offeredIn reply: Data, maxBytes: Int) throws -> Int {
        guard case let .uint(value)? = MsgPack.decodeValue(reply) else { throw BlobFetchError.notHeld }
        if value == refused { throw BlobFetchError.notHeld }
        if value == busy { throw BlobFetchError.busy }
        guard value <= UInt64(max(0, maxBytes)) else { throw BlobFetchError.tooLarge }
        return Int(value)
    }

    /// `bytes` when their SHA-256 is `blob`; throws `.hashMismatch` otherwise.
    static func verified(_ bytes: Data, blob: BlobID) throws -> Data {
        guard Data(SHA256.hash(data: bytes)) == blob else { throw BlobFetchError.hashMismatch }
        return bytes
    }
}

/// Whether a Resource's progress already shows more than `maxBytes` coming: its segment count (ReTiCA
/// splits a Resource into `LinkSession.maxEfficientSize` segments, so every one but the last is full),
/// or the bytes received so far. ReTiCA reports no advertised total size for the whole Resource, so
/// this is the earliest a requester can tell.
func blobExceedsCeiling(maxBytes: Int, bytesDone: Int, segment: Int, segments: Int) -> Bool {
    let full = LinkSession.maxEfficientSize
    // At least `segments - 1` full segments and one more byte.
    let ceiling = max(0, maxBytes)
    if segments - 1 >= ceiling / full + (ceiling % full == 0 ? 0 : 1) { return true }
    // `segment <= segments`, so `before` stays below `ceiling + full` (no overflow; `bytesDone` is off the wire).
    let before = max(0, min(segment, segments) - 1) * full
    return max(0, bytesDone - BlobWire.segmentOverhead) > ceiling - before
}

/// Bytes received so far of a `size`-byte blob, from ReTiCA's per-segment Resource progress
/// (finished segments plus this segment's share, as `LXMFNode.transferFraction`).
func blobBytesDone(size: Int, bytesDone: Int, bytesTotal: Int, segment: Int, segments: Int) -> Int {
    guard bytesTotal > 0, segments > 0 else { return 0 }
    let within = min(max(Double(bytesDone) / Double(bytesTotal), 0), 1)
    let index = min(max(segment, 1), segments)
    let fraction = (Double(index - 1) + within) / Double(segments)
    return min(size, Int((fraction * Double(size)).rounded(.down)))
}

/// The Resource delegates a blob transfer cares about, by link.
public enum BlobResourceSignal: Equatable, Sendable {
    case received(linkID: Data, data: Data)
    case concluded(linkID: Data)
    case failed(linkID: Data)
    case progress(linkID: Data, receiving: Bool, bytesDone: Int, bytesTotal: Int, segment: Int, segments: Int)

    init?(_ delegate: TransportEndpoint.Action.Delegate) {
        switch delegate {
        case let .resourceReceived(linkID, data):
            self = .received(linkID: linkID, data: data)
        case let .resourceConcluded(linkID, _):
            self = .concluded(linkID: linkID)
        case let .resourceFailed(linkID, _, _):
            self = .failed(linkID: linkID)
        case let .resourceProgress(linkID, _, role, done, total, segment, segments):
            self = .progress(linkID: linkID, receiving: role == .receiver, bytesDone: done, bytesTotal: total,
                             segment: segment, segments: segments)
        default:
            return nil
        }
    }

    var linkID: Data {
        switch self {
        case let .received(linkID, _), let .concluded(linkID), let .failed(linkID),
             let .progress(linkID, _, _, _, _, _):
            return linkID
        }
    }
}

/// Correlates the Resource arriving on a fetch's link to the fetch awaiting it. A link is `expect`ed
/// BEFORE its request goes out, so a Resource whose advertisement overtakes the reply is buffered,
/// not lost. Each awaited link resolves exactly once: with the bytes, a failure (`resourceFailed`,
/// link closed, runtime stop), its no-progress timeout, or its task's cancellation. Copied from Nbhd.
final class BlobReceiveCorrelator: @unchecked Sendable {
    typealias Sleep = @Sendable (Double) async -> Void

    private struct Slot {
        var continuation: CheckedContinuation<Data, Error>?
        var outcome: Result<Data, Error>?
        var size = 0
        /// The fetch's ceiling: a Resource whose progress shows more fails the fetch with `.tooLarge`.
        var maxBytes = Int.max
        var progress: (@Sendable (Int, Int) -> Void)?
        /// Bumped by every Resource event on the link: the watchdog's "still moving" signal.
        var activity: UInt64 = 0
    }

    private let lock = NSLock()
    private var slots: [Data: Slot] = [:]
    private let sleep: Sleep

    /// `sleep` is how the no-progress window elapses (default `Task.sleep`): a test seam.
    init(sleep: Sleep? = nil) {
        self.sleep = sleep ?? { seconds in try? await Task.sleep(for: .seconds(seconds)) }
    }

    /// Start collecting Resource events on `linkID` (before the request is sent), failing the fetch with
    /// `BlobFetchError.tooLarge` once a Resource's progress shows more than `maxBytes` coming.
    func expect(_ linkID: Data, maxBytes: Int = .max) {
        lock.lock()
        var slot = Slot()
        slot.maxBytes = maxBytes
        slots[linkID] = slot
        lock.unlock()
    }

    /// Stop collecting on `linkID` (the fetch ended without awaiting a Resource).
    func forget(_ linkID: Data) {
        lock.lock()
        slots[linkID] = nil
        lock.unlock()
    }

    /// Route one Resource event. Returns whether a fetch owns the link.
    @discardableResult
    func handle(_ signal: BlobResourceSignal) -> Bool {
        switch signal {
        case let .received(linkID, data):
            return finish(linkID, .success(data))
        case let .failed(linkID):
            return finish(linkID, .failure(MeshLinkError.linkFailed))
        case .concluded:
            return owns(signal.linkID)   // a sender-side event: nothing to resolve here
        case let .progress(linkID, receiving, done, total, segment, segments):
            lock.lock()
            guard var slot = slots[linkID] else { lock.unlock(); return false }
            slot.activity &+= 1
            slots[linkID] = slot
            lock.unlock()
            // Oversized: fail now (the fetch then closes the link), before ReTiCA buffers the rest.
            if receiving, blobExceedsCeiling(maxBytes: slot.maxBytes, bytesDone: done, segment: segment,
                                             segments: segments) {
                finish(linkID, .failure(BlobFetchError.tooLarge))
                return true
            }
            if receiving, let progress = slot.progress {
                progress(blobBytesDone(size: slot.size, bytesDone: done, bytesTotal: total,
                                       segment: segment, segments: segments), slot.size)
            }
            return true
        }
    }

    /// The link closed under its fetch.
    func linkClosed(_ linkID: Data) {
        finish(linkID, .failure(MeshLinkError.linkFailed))
    }

    /// Runtime stop: fail every fetch.
    func failAll() {
        lock.lock()
        let ids = Array(slots.keys)
        lock.unlock()
        for id in ids { finish(id, .failure(MeshLinkError.linkFailed)) }
    }

    var pendingCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return slots.count
    }

    /// Await the `size`-byte Resource on an `expect`ed `linkID`, failing with `MeshLinkError.timeout`
    /// after `idleTimeout` seconds with no Resource event on it.
    func awaitResource(
        on linkID: Data, size: Int, idleTimeout: Double,
        progress: @escaping @Sendable (Int, Int) -> Void
    ) async throws -> Data {
        let watchdog = WatchdogBox()
        defer { watchdog.task?.cancel() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
                lock.lock()
                guard var slot = slots[linkID] else {
                    lock.unlock()
                    continuation.resume(throwing: MeshLinkError.linkFailed)
                    return
                }
                if let outcome = slot.outcome {
                    slots[linkID] = nil
                    lock.unlock()
                    continuation.resume(with: outcome)
                    return
                }
                slot.continuation = continuation
                slot.size = size
                slot.progress = progress
                slots[linkID] = slot
                lock.unlock()
                if Task.isCancelled {
                    finish(linkID, .failure(CancellationError()))
                    return
                }
                let sleep = self.sleep
                watchdog.task = Task { [weak self] in
                    while true {
                        guard let seen = self?.activity(linkID) else { return }
                        await sleep(idleTimeout)
                        guard !Task.isCancelled, let self else { return }
                        if self.activity(linkID) == seen {
                            self.finish(linkID, .failure(MeshLinkError.timeout))
                            return
                        }
                    }
                }
            }
        } onCancel: {
            finish(linkID, .failure(CancellationError()))
        }
    }

    // MARK: Internals

    private func owns(_ linkID: Data) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return slots[linkID] != nil
    }

    private func activity(_ linkID: Data) -> UInt64? {
        lock.lock()
        defer { lock.unlock() }
        return slots[linkID]?.activity
    }

    /// Resolve `linkID`'s fetch: resume its waiter, or keep the outcome until it awaits. Only the
    /// first outcome counts. Returns whether a fetch owned the link.
    @discardableResult
    private func finish(_ linkID: Data, _ outcome: Result<Data, Error>) -> Bool {
        lock.lock()
        guard var slot = slots[linkID] else { lock.unlock(); return false }
        if let continuation = slot.continuation {
            slots[linkID] = nil
            lock.unlock()
            continuation.resume(with: outcome)
            return true
        }
        if slot.outcome == nil { slot.outcome = outcome }
        slots[linkID] = slot
        lock.unlock()
        return true
    }
}

private final class WatchdogBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _task: Task<Void, Never>?
    var task: Task<Void, Never>? {
        get { lock.lock(); defer { lock.unlock() }; return _task }
        set { lock.lock(); defer { lock.unlock() }; _task = newValue }
    }
}

/// The links this device is sending a blob on. ReTiCA keeps ONE segmented send per link, so a second
/// request on a busy link is answered busy; and at most `maxSends` blobs go out at once, so a request
/// beyond that is answered busy too and the requester tries its next candidate. A link is reserved
/// before the provider runs (two requests racing on one link cannot both pass) and released when its
/// Resource concludes or fails, the link closes, or the runtime stops. Copied from Nbhd.
final class BlobSendLedger: @unchecked Sendable {
    private let lock = NSLock()
    private var busy: Set<Data> = []
    private let maxSends: Int

    init(maxSends: Int) {
        self.maxSends = maxSends
    }

    /// Whether `linkID` was free and a send slot was open (the link is now reserved).
    func reserve(_ linkID: Data) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard busy.count < maxSends else { return false }
        return busy.insert(linkID).inserted
    }

    func release(_ linkID: Data) {
        lock.lock()
        busy.remove(linkID)
        lock.unlock()
    }

    func isReserved(_ linkID: Data) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return busy.contains(linkID)
    }

    func releaseAll() {
        lock.lock()
        busy = []
        lock.unlock()
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return busy.count
    }
}
