import Foundation

/// Why a Link request failed.
public enum MeshLinkError: Error, Equatable, Sendable {
    /// No link, or no response, within the timeout.
    case timeout
    /// The link could not be established, the request failed, or the link closed under it.
    case linkFailed
}

/// Correlates `MeshRoot`'s Link delegates (`linkEstablished`/`linkFailed`, then
/// `responseReceived`/`requestFailed`/`linkClosed`) to the requests awaiting them. Copied from
/// Nbhd's `NbhdMesh/LinkRequestCorrelator.swift`.
///
/// Every waiter carries a unique token, never one continuation per peer: two overlapping requests to
/// one peer used to overwrite each other's continuation in Nbhd (live-smoke bug 2).
/// - Link waiters queue FIFO per destination. `openLink` returns no handle, so a
///   `linkEstablished`/`linkFailed` for a destination goes to the OLDEST waiter for it. Links to one
///   destination are interchangeable (each carries exactly one request), so FIFO is correct.
/// - Response waiters are keyed by link id (one request per link).
/// - A timeout, a task cancellation or `failAll` removes only ITS OWN token's waiter.
///
/// Every continuation is resumed exactly once.
final class LinkRequestCorrelator: @unchecked Sendable {
    typealias Sleep = @Sendable (Double) async -> Void

    private struct Waiter {
        let token: UUID
        let continuation: CheckedContinuation<Data, Error>
    }

    private let lock = NSLock()
    private var linkWaiters: [Data: [Waiter]] = [:]
    private var responseWaiters: [Data: Waiter] = [:]
    private let sleep: Sleep

    /// `sleep` is how a timeout elapses (default: `Task.sleep`): a test passes its clock.
    init(sleep: Sleep? = nil) {
        self.sleep = sleep ?? { seconds in try? await Task.sleep(for: .seconds(seconds)) }
    }

    // MARK: Awaiting

    /// Await a link to `destination`: registers a FIFO waiter, then runs `trigger` (the open).
    func awaitLink(
        to destination: Data, timeout: Double,
        isolation: isolated (any Actor)? = #isolation,
        trigger: () -> Void
    ) async throws -> Data {
        try await wait(timeout: timeout, isolation: isolation, trigger: trigger,
                       register: { waiter in self.linkWaiters[destination, default: []].append(waiter) },
                       claim: { token in self.claimLinkWaiter(destination: destination, token: token) })
    }

    /// Await the response on `linkID`: registers the waiter, then runs `trigger` (the request send).
    func awaitResponse(
        on linkID: Data, timeout: Double,
        isolation: isolated (any Actor)? = #isolation,
        trigger: () -> Void
    ) async throws -> Data {
        try await wait(timeout: timeout, isolation: isolation, trigger: trigger,
                       register: { waiter in self.responseWaiters[linkID] = waiter },
                       claim: { token in self.claimResponseWaiter(linkID: linkID, token: token) })
    }

    // MARK: Outcomes

    /// A link to `destination` came up. Returns false when no request was waiting for it.
    @discardableResult
    func linkEstablished(linkID: Data, destination: Data) -> Bool {
        guard let waiter = popOldestLinkWaiter(destination) else { return false }
        waiter.continuation.resume(returning: linkID)
        return true
    }

    func linkFailed(destination: Data) {
        popOldestLinkWaiter(destination)?.continuation.resume(throwing: MeshLinkError.linkFailed)
    }

    func responseReceived(linkID: Data, data: Data) {
        takeResponseWaiter(linkID)?.continuation.resume(returning: data)
    }

    /// The request on `linkID` failed, or the link closed under it.
    func requestFailed(linkID: Data) {
        takeResponseWaiter(linkID)?.continuation.resume(throwing: MeshLinkError.linkFailed)
    }

    /// Transport stop: fail every outstanding waiter so no request outlives its transport.
    func failAll() {
        lock.lock()
        let all = linkWaiters.values.flatMap { $0 } + Array(responseWaiters.values)
        linkWaiters = [:]
        responseWaiters = [:]
        lock.unlock()
        for waiter in all { waiter.continuation.resume(throwing: MeshLinkError.linkFailed) }
    }

    /// Outstanding waiters (link + response), for tests and diagnostics.
    var pendingCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return linkWaiters.values.reduce(0) { $0 + $1.count } + responseWaiters.count
    }

    // MARK: Internals

    private func wait(
        timeout: Double,
        isolation: isolated (any Actor)?,
        trigger: () -> Void,
        register: @escaping (Waiter) -> Void,
        claim: @escaping @Sendable (UUID) -> CheckedContinuation<Data, Error>?
    ) async throws -> Data {
        let token = UUID()
        let timer: LockedBox<Task<Void, Never>?> = LockedBox(nil)
        defer { timer.value?.cancel() }
        return try await withTaskCancellationHandler {
            // `isolation:` keeps the body (and so `trigger`, a main-actor store send) on the
            // CALLER's executor.
            try await withCheckedThrowingContinuation(isolation: isolation) { (continuation: CheckedContinuation<Data, Error>) in
                lock.lock()
                register(Waiter(token: token, continuation: continuation))
                lock.unlock()
                // Cancelled before we registered: the handler below already ran and found nothing.
                if Task.isCancelled {
                    claim(token)?.resume(throwing: CancellationError())
                    return
                }
                let sleep = self.sleep
                timer.value = Task {
                    await sleep(timeout)
                    guard !Task.isCancelled else { return }
                    claim(token)?.resume(throwing: MeshLinkError.timeout)
                }
                trigger()
            }
        } onCancel: {
            claim(token)?.resume(throwing: CancellationError())
        }
    }

    private func claimLinkWaiter(destination: Data, token: UUID) -> CheckedContinuation<Data, Error>? {
        lock.lock()
        defer { lock.unlock() }
        guard var queue = linkWaiters[destination],
              let index = queue.firstIndex(where: { $0.token == token }) else { return nil }
        let waiter = queue.remove(at: index)
        linkWaiters[destination] = queue.isEmpty ? nil : queue
        return waiter.continuation
    }

    private func claimResponseWaiter(linkID: Data, token: UUID) -> CheckedContinuation<Data, Error>? {
        lock.lock()
        defer { lock.unlock() }
        guard let waiter = responseWaiters[linkID], waiter.token == token else { return nil }
        responseWaiters[linkID] = nil
        return waiter.continuation
    }

    private func popOldestLinkWaiter(_ destination: Data) -> Waiter? {
        lock.lock()
        defer { lock.unlock() }
        guard var queue = linkWaiters[destination], !queue.isEmpty else { return nil }
        let waiter = queue.removeFirst()
        linkWaiters[destination] = queue.isEmpty ? nil : queue
        return waiter
    }

    private func takeResponseWaiter(_ linkID: Data) -> Waiter? {
        lock.lock()
        defer { lock.unlock() }
        return responseWaiters.removeValue(forKey: linkID)
    }
}

/// A tiny lock-guarded box.
private final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: Value
    init(_ value: Value) { _value = value }
    var value: Value {
        get { lock.lock(); defer { lock.unlock() }; return _value }
        set { lock.lock(); defer { lock.unlock() }; _value = newValue }
    }
}
