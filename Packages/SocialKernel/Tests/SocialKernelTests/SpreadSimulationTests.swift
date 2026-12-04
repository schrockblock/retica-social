import Foundation
import Testing
@testable import SocialKernel

/// A discrete-event model of one record spreading through a large circle whose phones are mostly
/// asleep, driving the real `Spread.seeds` and `Spread.forwardTargets`. Ported from
/// `docs/superpowers/specs/2026-12-02-large-groups-model.py`, with the plan's numbers:
///
/// - Each member is awake 07:00 to 23:00 and opens the app `opens` times per awake day
///   (a Bernoulli trial each awake minute, as the Python model; sampled here by geometric gaps,
///   which is the same distribution), for `sessionMinutes` each.
/// - The author is online when posting, at `postMinute` of day one.
/// - A packet to a sleeping member waits in its push inbox and is read at its next open; to an
///   awake member it is read at once.
/// - A member that reads the record for the first time while awake, within
///   `forwardMaxAgeMilliseconds` of the post, forwards it to `Spread.forwardTargets`, excluding
///   the author and the member it came from.
/// - An awake member without the record reconciles at open and every `reconcileInterval` with up
///   to `reconcilePeers` other awake members, and gets it if any of them holds it.
///
/// What it leaves out (all make reality worse): every record fits one packet; every push
/// arrives; any two awake phones reach each other at once; one time zone; one record at a time;
/// no always-on members unless `alwaysOn` says so.
struct SpreadSimulation {
    struct Config {
        var members: Int
        var opens: Int
        var sessionMinutes: Int
        var postMinute = 12 * 60
        var days = 3
        var forwarding = true
        var limits = SpreadLimits.standard
        /// Members each phone knows (forward targets are chosen from these). nil: everyone.
        var knownMembers: Int? = nil
    }

    struct Result {
        /// Share of non-author members holding the record by the end of their first session
        /// that starts after the post (and second).
        var firstLook: Double
        var secondLook: Double
        /// Share of all members holding it at the end of the horizon.
        var heldAtEnd: Double
        var authorPackets: Int
        /// The most packets any other member sent.
        var maxOtherPackets: Int
        var totalPackets: Int
        /// Reconcile pulls that fetched the record.
        var pulledTransfers: Int
    }

    static let day = 1_440
    static let awakeStart = 7 * 60
    static let awakeEnd = 23 * 60

    /// Sessions `[start, end)` in minutes over `days`, for one member.
    static func sessions(opens: Int, minutes: Int, days: Int, rng: inout SeededGenerator) -> [(Int, Int)] {
        let horizon = days * day
        let p = Double(opens) / Double(awakeEnd - awakeStart)
        var out: [(Int, Int)] = []
        var t = 0
        func isAwake(_ t: Int) -> Bool { let m = t % day; return m >= awakeStart && m < awakeEnd }
        func nextAwake(_ t: Int) -> Int {
            if isAwake(t) { return t }
            let m = t % day
            return m < awakeStart ? t - m + awakeStart : t - m + day + awakeStart
        }
        while t < horizon {
            // Awake minutes that fail before the next open.
            let u = Double.random(in: Double.leastNonzeroMagnitude..<1, using: &rng)
            var k = Int((log(u) / log(1 - p)).rounded(.down))
            t = nextAwake(t)
            while k > 0, t < horizon {
                let left = awakeEnd - t % day
                if k < left { t += k; k = 0 } else { k -= left; t = nextAwake(t + left) }
            }
            guard t < horizon else { break }
            out.append((t, t + minutes))
            t += minutes
        }
        return out
    }

    static func run(_ config: Config, seed: UInt64) -> Result {
        let n = config.members
        let horizon = config.days * day
        let limits = config.limits
        var scheduleRNG = SeededGenerator(seed: seed)
        var rng = SeededGenerator(seed: seed &* 31 &+ 7)

        let ids = spreadMembers(n, salt: 0xC3)
        var index: [IdentityHash: Int] = [:]
        for (i, id) in ids.enumerated() { index[id] = i }
        let everyone = Set(ids)
        let record = RecordID(unchecked: Data((0..<32).map { _ in UInt8.random(in: 0...255, using: &rng) }))
        let author = 0

        var sessions = (0..<n).map { _ in
            Self.sessions(opens: config.opens, minutes: config.sessionMinutes, days: config.days, rng: &scheduleRNG)
        }
        sessions[author].append((config.postMinute, config.postMinute + config.sessionMinutes))
        sessions[author].sort { $0.0 < $1.0 }

        var startsAt = [[Int]](repeating: [], count: horizon + 1)
        var onlineAt = [[Int]](repeating: [], count: horizon + 1)
        /// For each member online at minute t, the start of the session it is in.
        var sessionStart = [Int](repeating: -1, count: n)
        for (i, list) in sessions.enumerated() {
            for (a, b) in list where a < horizon {
                startsAt[a].append(i)
                for t in a..<min(b, horizon) { onlineAt[t].append(i) }
            }
        }

        var holder = [Bool](repeating: false, count: n)
        var gotAt = [Int?](repeating: nil, count: n)
        var inbox = [Int?](repeating: nil, count: n)   // who the first waiting packet came from
        var sent = [Int](repeating: 0, count: n)
        var online = [Bool](repeating: false, count: n)
        var pulled = 0
        let forwardMinutes = Int(limits.forwardMaxAgeMilliseconds / 60_000)

        // Forward targets come from what each phone knows: everyone, or (`knownMembers`) one of
        // 64 random partial member lists of that size, phone i using list i % 64 (a phone that
        // has paged only part of the roster).
        var views: [Set<IdentityHash>] = []
        if let k = config.knownMembers, k < n {
            views = (0..<64).map { _ in Set(ids.shuffled(using: &rng).prefix(k)) }
        }
        func known(by i: Int) -> Set<IdentityHash> {
            views.isEmpty ? everyone : views[i % views.count]
        }

        func obtain(_ first: Int, at t: Int, from firstSender: Int) {
            var queue = [(first, firstSender)]
            while let next = queue.popLast() {
                let (i, sender) = next
                guard !holder[i] else { continue }
                holder[i] = true
                gotAt[i] = t
                guard config.forwarding, i != author, t - config.postMinute <= forwardMinutes else { continue }
                let targets = Spread.forwardTargets(
                    record: record, kind: .post, participants: known(by: i), me: ids[i],
                    excluding: [ids[author], ids[sender]], limits: limits)
                for target in targets {
                    guard let j = index[target] else { continue }
                    sent[i] += 1
                    if online[j] { queue.append((j, i)) } else if inbox[j] == nil { inbox[j] = i }
                }
            }
        }

        var previous: [Int] = []
        let interval = Int(limits.reconcileInterval.components.seconds / 60)
        for t in config.postMinute..<horizon {
            for i in previous { online[i] = false }
            let now = onlineAt[t]
            for i in now { online[i] = true }
            previous = now
            for i in startsAt[t] { sessionStart[i] = t }

            if t == config.postMinute {
                holder[author] = true
                gotAt[author] = t
                let seeds = Spread.seeds(record: record, kind: .post, participants: everyone, interested: [],
                                         me: ids[author], limits: limits)
                for seed in seeds {
                    guard let j = index[seed] else { continue }
                    sent[author] += 1
                    if online[j] { obtain(j, at: t, from: author) } else if inbox[j] == nil { inbox[j] = author }
                }
            }
            for i in startsAt[t] {
                if let from = inbox[i] { obtain(i, at: t, from: from) }
            }
            for i in now where !holder[i] {
                guard (t - sessionStart[i]) % interval == 0, now.count > 1 else { continue }
                for _ in 0..<min(limits.reconcilePeers, now.count - 1) {
                    var j = now[Int.random(in: 0..<now.count, using: &rng)]
                    while j == i { j = now[Int.random(in: 0..<now.count, using: &rng)] }
                    if holder[j] { pulled += 1; obtain(i, at: t, from: j); break }
                }
            }
        }

        var first = 0, second = 0, looked1 = 0, looked2 = 0
        for i in 1..<n {
            let later = sessions[i].filter { $0.0 > config.postMinute }
            if later.count >= 1 {
                looked1 += 1
                if let got = gotAt[i], got < later[0].1 { first += 1 }
            }
            if later.count >= 2 {
                looked2 += 1
                if let got = gotAt[i], got < later[1].1 { second += 1 }
            }
        }
        return Result(
            firstLook: Double(first) / Double(max(1, looked1)),
            secondLook: Double(second) / Double(max(1, looked2)),
            heldAtEnd: Double(holder.filter { $0 }.count) / Double(n),
            authorPackets: sent[author],
            maxOtherPackets: sent.dropFirst().max() ?? 0,
            totalPackets: sent.reduce(0, +),
            pulledTransfers: pulled)
    }

    /// The mean of `trials` runs (seeds `seed`, `seed + 1`, ...); packet maxima are the maxima.
    static func average(_ config: Config, trials: Int, seed: UInt64) -> Result {
        // Runs are independent and deterministic per seed, so they run side by side.
        final class Box: @unchecked Sendable {
            let lock = NSLock()
            var runs: [Int: Result] = [:]
        }
        let box = Box()
        DispatchQueue.concurrentPerform(iterations: trials) { trial in
            let result = run(config, seed: seed &+ UInt64(trial))
            box.lock.lock()
            box.runs[trial] = result
            box.lock.unlock()
        }
        let runs = (0..<trials).compactMap { box.runs[$0] }
        let count = Double(runs.count)
        return Result(
            firstLook: runs.map(\.firstLook).reduce(0, +) / count,
            secondLook: runs.map(\.secondLook).reduce(0, +) / count,
            heldAtEnd: runs.map(\.heldAtEnd).reduce(0, +) / count,
            authorPackets: runs.map(\.authorPackets).max() ?? 0,
            maxOtherPackets: runs.map(\.maxOtherPackets).max() ?? 0,
            totalPackets: Int((Double(runs.map(\.totalPackets).reduce(0, +)) / count).rounded()),
            pulledTransfers: Int((Double(runs.map(\.pulledTransfers).reduce(0, +)) / count).rounded()))
    }
}

/// The guards on spread: coverage where the plan promises it, and the per-phone packet budget.
/// Fixed seeds, so the figures are stable from run to run.
@Suite struct SpreadSimulationTests {
    static let busy = (opens: 6, minutes: 3)
    static let quiet = (opens: 2, minutes: 2)

    /// The mean of 12 runs. Single runs vary: in a 64-run sample (seeds 9,000 to 9,063) the mean
    /// first look was 99.4% and the lowest single run 95.7%, so fewer runs make this guard a
    /// coin toss rather than a measurement.
    @Test func busyThousandReachesEveryoneAtFirstLook() {
        let result = SpreadSimulation.average(
            .init(members: 1_000, opens: Self.busy.opens, sessionMinutes: Self.busy.minutes), trials: 12, seed: 9_000)
        print("SPREAD-GUARD busy 1000: first look \(result.firstLook), second \(result.secondLook)")
        #expect(result.firstLook >= 0.99, "first look \(result.firstLook)")
        // ...with the bounded sending the plan fixes, not by sending more. (Without this line the
        // guard survives seeds being dropped: pulls plus a large forward still reach 99%.)
        #expect(result.authorPackets == 32, "author \(result.authorPackets)")
        #expect(result.maxOtherPackets <= SpreadLimits.standard.forward(knownMembers: 1_000),
                "most by another phone \(result.maxOtherPackets)")
    }

    @Test func quietHundredIsRescuedByForwarding() {
        let config = SpreadSimulation.Config(members: 100, opens: Self.quiet.opens, sessionMinutes: Self.quiet.minutes)
        var silent = config
        silent.forwarding = false
        let with = SpreadSimulation.average(config, trials: 40, seed: 100)
        let without = SpreadSimulation.average(silent, trials: 40, seed: 100)
        print("SPREAD-GUARD quiet 100: with forwarding first \(with.firstLook) second \(with.secondLook); "
              + "without first \(without.firstLook) second \(without.secondLook)")
        #expect(with.firstLook >= 0.65, "first look \(with.firstLook)")
        #expect(with.secondLook >= 0.80, "second look \(with.secondLook)")
        #expect(with.firstLook - without.firstLook >= 0.15,
                "with forwarding \(with.firstLook), without \(without.firstLook)")
    }

    /// One busy run per size, shared by the two traffic guards (a static `let` is built once,
    /// on first use, and each size independently).
    static let run100 = budgetRun(100)
    static let run300 = budgetRun(300)
    static let run1000 = budgetRun(1_000)
    static let run3000 = budgetRun(3_000)

    static func budgetRun(_ members: Int) -> SpreadSimulation.Result {
        let result = SpreadSimulation.run(
            .init(members: members, opens: busy.opens, sessionMinutes: busy.minutes), seed: UInt64(members))
        print("SPREAD-GUARD budget \(members) members: author \(result.authorPackets), most by another phone "
              + "\(result.maxOtherPackets), total \(result.totalPackets), first look \(result.firstLook)")
        return result
    }

    static func budget(_ members: Int) -> SpreadSimulation.Result {
        switch members {
        case 100: run100
        case 300: run300
        case 1_000: run1000
        default: run3000
        }
    }

    @Test(arguments: [100, 300, 1_000, 3_000])
    func noPhoneExceedsItsBudget(members: Int) {
        let result = Self.budget(members)
        #expect(result.authorPackets <= 32, "author \(result.authorPackets)")
        #expect(result.authorPackets == 32)
        #expect(result.maxOtherPackets <= SpreadLimits.standard.forward(knownMembers: members),
                "most by another phone \(result.maxOtherPackets)")
    }

    @Test(arguments: [100, 300, 1_000, 3_000])
    func totalTrafficPerMemberIsBounded(members: Int) {
        let result = Self.budget(members)
        #expect(Double(result.totalPackets) <= 4 * Double(members),
                "\(result.totalPackets) packets for \(members) members")
    }

    /// Prints the limits table for `docs/testing/spread-limits.md`. Off unless SPREAD_REPORT is set.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["SPREAD_REPORT"] != nil))
    func publishLimitsTable() throws {
        let signer = Signer.ephemeral()
        let (circle, _) = CircleID.mint(owner: signer.identity)
        let join = try #require(RecordEnvelope(try signer.sign(JoinBody(circle: circle), kind: .join,
                                                              scope: .circle(circle), issuedAt: 1_765_000_000_000)))
        let joinBytes = join.bytes.count
        print("SPREAD one signed join: \(joinBytes) bytes")
        print("SPREAD | Members | Group | Simulated | First look | Second look | Held after 3 days | Total packets | Packets per member | Author packets | Most by another phone | Pulls that fetched it | Bytes of every join | Seconds |")
        print("SPREAD |---|---|---|---|---|---|---|---|---|---|---|---|---|")
        for members in [100, 1_000, 10_000, 100_000] {
            for (label, schedule) in [("busy", Self.busy), ("quiet", Self.quiet)] {
                var config = SpreadSimulation.Config(members: members, opens: schedule.opens,
                                                     sessionMinutes: schedule.minutes)
                let trials = members <= 100 ? 40 : (members <= 1_000 ? 4 : 1)
                var simulated = "\(trials) runs, 3 days"
                if members >= 100_000 {
                    // Every forwarder hashing all 100,000 members is 10^10 hashes: too slow to
                    // simulate. Forwards are drawn from a 2,000-member partial list instead
                    // (`forward(knownMembers:)` is 1 at both sizes).
                    config.knownMembers = 2_000
                    simulated = "1 run, 3 days, forwards chosen from 2,000 known members"
                }
                let clock = ContinuousClock()
                var result: SpreadSimulation.Result?
                let elapsed = clock.measure {
                    result = SpreadSimulation.average(config, trials: trials, seed: UInt64(members) &* 3 &+ 11)
                }
                let r = try #require(result)
                let joins = Double(joinBytes * members)
                let joinText = joins >= 1_000_000 ? String(format: "%.1f MB", joins / 1_000_000)
                    : String(format: "%.0f KB", joins / 1_000)
                print(String(format: "SPREAD | %d | %@ | %@ | %.1f%% | %.1f%% | %.1f%% | %d | %.2f | %d | %d | %d | %@ | %.0f |",
                             members, label, simulated, 100 * r.firstLook, 100 * r.secondLook, 100 * r.heldAtEnd,
                             r.totalPackets, Double(r.totalPackets) / Double(members), r.authorPackets,
                             r.maxOtherPackets, r.pulledTransfers, joinText,
                             Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18))
            }
        }
    }
}
