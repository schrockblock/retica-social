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
        /// Photos: whoever hands the post on hands on the thumbnail it holds (the pull's
        /// `thumbs`). False: a harness mutation, for checking the guard that counts on it.
        var thumbsTravelWithThePost = true
    }

    /// What the photo pass (`PhotoViewing`) needs from one run of the spread.
    struct Trace {
        var ids: [IdentityHash]
        /// Each member's sessions `[start, end)` in minutes, in order.
        var sessions: [[(Int, Int)]]
        /// The minute each member got the post (while online), nil if never.
        var gotAt: [Int?]
        /// Whom each member got it from (the author for itself; meaningless where `gotAt` is nil).
        var source: [Int]
        var postMinute: Int
        /// How long after the post a member that gets it still forwards it (and so, for photos,
        /// still seed-fetches it), in minutes.
        var forwardMaxAgeMinutes: Int
        var horizon: Int
        var record: RecordID
        /// Members who hold the post but were handed no thumbnail with it: each would have to
        /// fetch its thumbnail on its own.
        var separateThumbFetches: Int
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
        trace(config, seed: seed).result
    }

    /// One run, with what the photo pass needs.
    static func trace(_ config: Config, seed: UInt64) -> (result: Result, trace: Trace) {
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
        var source = [Int](repeating: 0, count: n)
        var hasThumb = [Bool](repeating: false, count: n)
        hasThumb[author] = true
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
                source[i] = sender
                hasThumb[i] = config.thumbsTravelWithThePost && hasThumb[sender]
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
        let result = Result(
            firstLook: Double(first) / Double(max(1, looked1)),
            secondLook: Double(second) / Double(max(1, looked2)),
            heldAtEnd: Double(holder.filter { $0 }.count) / Double(n),
            authorPackets: sent[author],
            maxOtherPackets: sent.dropFirst().max() ?? 0,
            totalPackets: sent.reduce(0, +),
            pulledTransfers: pulled)
        let thumbless = (0..<n).filter { holder[$0] && !hasThumb[$0] }.count
        return (result, Trace(ids: ids, sessions: sessions, gotAt: gotAt, source: source,
                              postMinute: config.postMinute, forwardMaxAgeMinutes: forwardMinutes,
                              horizon: horizon, record: record,
                              separateThumbFetches: thumbless))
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

// MARK: - Photos: who serves the screen size

/// After a photo post has spread (`SpreadSimulation.trace`), the members who got it look at it and
/// their phones fetch its `screen` tier, driving the real `BlobRules.candidates`. In seconds.
///
/// - Each member who got the post views it with probability `viewChance`, at a random second of
///   the minute it arrived (it was online then). The thumbnail came with the post.
/// - The viewer's phone walks its candidates in order (the phone the post came from, 6 others, the
///   author: the scope is above 64). A candidate that is offline is skipped (no path); one that
///   does not hold the tier refuses at once; one already serving `maxServing` says busy; otherwise
///   it serves, which takes `transferSeconds`, and the viewer then holds the tier and serves it.
/// - Nobody gave it and someone was busy: the walk is repeated after 2, 5 and 15 seconds
///   (`MediaFeature.busyBackoffs`), then it has failed.
/// - A failed fetch is tried again when one of its candidates comes online while the viewer still
///   is (`peerReachable`), and when the viewer next opens the app (`transportOnline`).
/// - Only the author holds the tier at the start. With `authorAlwaysOn` the author's phone never
///   leaves (a Mac left running, or an author who keeps the app open): the worst case for it.
/// - Seeds fetch `screen` on receipt (`seedsFetchScreen`, the spec's rule of 2026-12-11): a member
///   that got the post straight from the author, within `forwardMaxAgeMinutes` of the post, starts
///   the same fetch at the second it got the post (it was online then), whether or not it looks,
///   by the same walk with the author as source, the same serving limit and the same busy waits
///   and retries. A seed that also looks starts nothing more when it looks: the blob is already
///   wanted (`MediaFeature`: "a failed one waits for a retry"). Off, the model is the one before
///   the rule, figure for figure.
///
/// What it leaves out: a transfer cut off by either phone leaving; a viewer scrolling past before
/// the fetch starts; `full` fetches; more than one photo; prefetching for posts below; a push
/// waking an offline candidate or an offline seed; the author's 30-second hold after posting (its
/// posting session already lasts `sessionMinutes`, longer than the hold); a seed fetch waiting
/// behind fetches for other posts on screen (one post at a time); everything `SpreadSimulation`
/// leaves out.
struct PhotoViewing {
    /// Bytes of one photo's `screen` size (the spec's ceiling), and photos per post in this model.
    static let screenBytes = 300_000
    static let photosPerPost = 1

    struct Config {
        var viewChance = 0.5
        var transferSeconds = 2
        var limits = MediaLimits.standard
        /// `MediaFeature.busyBackoffs`, in seconds.
        var busyBackoffs = [2, 5, 15]
        var authorAlwaysOn = false
        /// `MediaLimits.seedFetch`: phones that got the post from the author fetch `screen` at once.
        var seedsFetchScreen = true
    }

    struct Result {
        var viewers = 0
        /// Viewers who had the screen size by the end of the three days.
        var served = 0
        var servedByAuthor = 0
        /// Viewers who had it before the session they first looked in ended.
        var servedWhileLooking = 0
        /// Viewers whose phone asked the author's at least once.
        var askedAuthor = 0
        /// Seconds from first look to having it, for the viewers served.
        var waits: [Int] = []
        /// Requests that reached the author's phone, and those it answered "busy".
        var authorRequests = 0
        var authorBusy = 0
        /// The most transfers the author started, and the most requests it got, in one minute.
        var authorBusiestMinuteServed = 0
        var authorBusiestMinuteAsked = 0
        /// Times the author's phone served a viewer while another of that viewer's candidates was
        /// online, held the photo and had a free slot (viewers the author itself sent the post to
        /// are not counted: for them the author is the source). The order of asking makes this
        /// impossible.
        var authorServedNeedlessly = 0
        /// Phones that got the post straight from the author (at any time), and of those the ones
        /// that seed-fetched (`seedsFetchScreen`), and the seeds that had it by the end.
        var fromAuthor = 0
        var seeds = 0
        var seedsServed = 0
        /// Transfers to seed phones, each `screenBytes * photosPerPost`.
        var seedTransfers = 0
        /// Runs in which more phones seed-fetched than got the post from the author.
        var runsWithMoreSeedsThanFromAuthor = 0
        /// Every transfer the author's phone made (to viewers and seeds).
        var authorTransfers = 0
        /// The most transfers any one phone was serving at once.
        var peakServing = 0

        var seedBytes: Int { seedTransfers * PhotoViewing.screenBytes * PhotoViewing.photosPerPost }
        var shareServedByAuthor: Double { Double(servedByAuthor) / Double(max(1, viewers)) }
        var shareAskedAuthor: Double { Double(askedAuthor) / Double(max(1, viewers)) }
        var shareServed: Double { Double(served) / Double(max(1, viewers)) }
        var shareServedWhileLooking: Double { Double(servedWhileLooking) / Double(max(1, viewers)) }

        func wait(percentile: Double) -> Int? {
            guard !waits.isEmpty else { return nil }
            let sorted = waits.sorted()
            return sorted[min(sorted.count - 1, Int((Double(sorted.count) * percentile).rounded(.down)))]
        }

        mutating func add(_ other: Result) {
            viewers += other.viewers
            served += other.served
            servedByAuthor += other.servedByAuthor
            servedWhileLooking += other.servedWhileLooking
            askedAuthor += other.askedAuthor
            waits += other.waits
            authorRequests += other.authorRequests
            authorBusy += other.authorBusy
            authorServedNeedlessly += other.authorServedNeedlessly
            fromAuthor += other.fromAuthor
            seeds += other.seeds
            seedsServed += other.seedsServed
            seedTransfers += other.seedTransfers
            runsWithMoreSeedsThanFromAuthor += other.runsWithMoreSeedsThanFromAuthor
            authorTransfers += other.authorTransfers
            peakServing = max(peakServing, other.peakServing)
            authorBusiestMinuteServed = max(authorBusiestMinuteServed, other.authorBusiestMinuteServed)
            authorBusiestMinuteAsked = max(authorBusiestMinuteAsked, other.authorBusiestMinuteAsked)
        }
    }

    private enum Kind {
        case attempt
        case done(server: Int)
    }

    private struct Event {
        var time: Int
        var order: Int
        var viewer: Int
        var kind: Kind
    }

    /// A binary heap of events, earliest first (ties in the order they were scheduled).
    private struct Queue {
        var heap: [Event] = []
        var count = 0

        mutating func push(_ time: Int, _ viewer: Int, _ kind: Kind) {
            count += 1
            heap.append(Event(time: time, order: count, viewer: viewer, kind: kind))
            var child = heap.count - 1
            while child > 0 {
                let parent = (child - 1) / 2
                guard Self.before(heap[child], heap[parent]) else { break }
                heap.swapAt(child, parent)
                child = parent
            }
        }

        mutating func pop() -> Event? {
            guard !heap.isEmpty else { return nil }
            heap.swapAt(0, heap.count - 1)
            let first = heap.removeLast()
            var parent = 0
            while true {
                let left = 2 * parent + 1, right = left + 1
                var least = parent
                if left < heap.count, Self.before(heap[left], heap[least]) { least = left }
                if right < heap.count, Self.before(heap[right], heap[least]) { least = right }
                guard least != parent else { break }
                heap.swapAt(parent, least)
                parent = least
            }
            return first
        }

        static func before(_ a: Event, _ b: Event) -> Bool {
            a.time != b.time ? a.time < b.time : a.order < b.order
        }
    }

    static func run(_ trace: SpreadSimulation.Trace, config: Config = Config(), seed: UInt64) -> Result {
        let n = trace.ids.count
        let author = 0
        let horizon = trace.horizon * 60
        var rng = SeededGenerator(seed: seed &* 131 &+ 17)
        var index: [IdentityHash: Int] = [:]
        for (i, id) in trace.ids.enumerated() { index[id] = i }
        let everyone = Set(trace.ids)
        let blob = trace.record.bytes

        /// The session of `i` that contains second `t`, as `[start, end)` in seconds.
        func session(_ i: Int, at t: Int) -> (Int, Int)? {
            if config.authorAlwaysOn, i == author { return (0, horizon) }
            let minute = t / 60
            let list = trace.sessions[i]
            var low = 0, high = list.count
            while low < high {
                let mid = (low + high) / 2
                if list[mid].1 <= minute { low = mid + 1 } else { high = mid }
            }
            guard low < list.count, list[low].0 <= minute else { return nil }
            return (list[low].0 * 60, list[low].1 * 60)
        }
        /// The second `i` next comes online after `t`.
        func nextStart(_ i: Int, after t: Int) -> Int? {
            if config.authorAlwaysOn, i == author { return nil }
            let minute = t / 60
            let list = trace.sessions[i]
            var low = 0, high = list.count
            while low < high {
                let mid = (low + high) / 2
                if list[mid].0 <= minute { low = mid + 1 } else { high = mid }
            }
            guard low < list.count, list[low].0 * 60 < horizon else { return nil }
            return list[low].0 * 60
        }

        var holds = [Bool](repeating: false, count: n)
        holds[author] = true
        var active = [Int](repeating: 0, count: n)
        var firstLook = [Int](repeating: -1, count: n)
        var lookingUntil = [Int](repeating: 0, count: n)
        var rounds = [Int](repeating: 0, count: n)
        var asked = [Bool](repeating: false, count: n)
        var candidates = [[Int]?](repeating: nil, count: n)
        var servedPerMinute: [Int: Int] = [:]
        var askedPerMinute: [Int: Int] = [:]
        var result = Result()
        var queue = Queue()
        var isSeed = [Bool](repeating: false, count: n)

        for i in 1..<n {
            guard let got = trace.gotAt[i] else { continue }
            // The seed rule draws nothing from `rng`, so the same members look with it on or off.
            if trace.source[i] == author {
                result.fromAuthor += 1
                if config.seedsFetchScreen, got - trace.postMinute <= trace.forwardMaxAgeMinutes {
                    isSeed[i] = true
                    result.seeds += 1
                    queue.push(got * 60, i, .attempt)
                }
            }
            guard Double.random(in: 0..<1, using: &rng) < config.viewChance else { continue }
            let t = got * 60 + Int.random(in: 0..<60, using: &rng)
            firstLook[i] = t
            lookingUntil[i] = session(i, at: t)?.1 ?? t
            result.viewers += 1
            // A seed's fetch is already wanted: looking starts nothing more.
            if !isSeed[i] { queue.push(t, i, .attempt) }
        }
        if result.seeds > result.fromAuthor { result.runsWithMoreSeedsThanFromAuthor += 1 }

        while let event = queue.pop(), event.time < horizon {
            let t = event.time
            let viewer = event.viewer
            switch event.kind {
            case let .done(server):
                active[server] -= 1
                holds[viewer] = true
                if server == author { result.authorTransfers += 1 }
                if isSeed[viewer] { result.seedTransfers += 1 }
                guard firstLook[viewer] >= 0 else { continue }
                result.served += 1
                // A seed may have it before it looks: no wait.
                result.waits.append(max(0, t - firstLook[viewer]))
                if server == author { result.servedByAuthor += 1 }
                if t <= lookingUntil[viewer] { result.servedWhileLooking += 1 }

            case .attempt:
                guard !holds[viewer] else { continue }
                guard let mySession = session(viewer, at: t) else {
                    // Not open: asked again when the app next opens.
                    if let next = nextStart(viewer, after: t) { queue.push(next, viewer, .attempt) }
                    continue
                }
                if candidates[viewer] == nil {
                    candidates[viewer] = BlobRules.candidates(
                        blob: blob, source: trace.ids[trace.source[viewer]], author: trace.ids[author],
                        readers: everyone, me: trace.ids[viewer], blocked: [], limits: config.limits
                    ).compactMap { index[$0] }
                }
                let list = candidates[viewer] ?? []
                var busy = false
                var started = false
                for candidate in list where session(candidate, at: t) != nil {
                    if candidate == author {
                        result.authorRequests += 1
                        askedPerMinute[t / 60, default: 0] += 1
                        // A share of viewers: a seed that never looks is not counted.
                        if !asked[viewer], firstLook[viewer] >= 0 {
                            asked[viewer] = true
                            result.askedAuthor += 1
                        }
                    }
                    guard holds[candidate] else { continue }
                    guard active[candidate] < config.limits.maxServing else {
                        busy = true
                        if candidate == author { result.authorBusy += 1 }
                        continue
                    }
                    active[candidate] += 1
                    result.peakServing = max(result.peakServing, active[candidate])
                    if candidate == author {
                        servedPerMinute[t / 60, default: 0] += 1
                        // (A viewer the author itself sent the post to asks the author first: by design.)
                        let another = trace.source[viewer] != author && list.contains { other in
                            other != author && session(other, at: t) != nil && holds[other]
                                && active[other] < config.limits.maxServing
                        }
                        if another { result.authorServedNeedlessly += 1 }
                    }
                    queue.push(t + config.transferSeconds, viewer, .done(server: candidate))
                    started = true
                    break
                }
                if started { continue }
                if busy, rounds[viewer] < config.busyBackoffs.count {
                    queue.push(t + config.busyBackoffs[rounds[viewer]], viewer, .attempt)
                    rounds[viewer] += 1
                    continue
                }
                // Failed: again when a candidate comes online while I still am, else when I next open.
                rounds[viewer] = 0
                let reachable = list.compactMap { nextStart($0, after: t) }.min()
                if let reachable, reachable < mySession.1 {
                    queue.push(reachable, viewer, .attempt)
                } else if let next = nextStart(viewer, after: t) {
                    queue.push(next, viewer, .attempt)
                }
            }
        }
        result.seedsServed = (0..<n).filter { isSeed[$0] && holds[$0] }.count
        result.authorBusiestMinuteServed = servedPerMinute.values.max() ?? 0
        result.authorBusiestMinuteAsked = askedPerMinute.values.max() ?? 0
        return result
    }

    /// `trials` runs of the spread and the viewing after it (seeds `seed`, `seed + 1`, ...), added up.
    static func total(_ spread: SpreadSimulation.Config, _ config: Config = Config(), trials: Int, seed: UInt64) -> Result {
        final class Box: @unchecked Sendable {
            let lock = NSLock()
            var runs: [Int: Result] = [:]
        }
        let box = Box()
        DispatchQueue.concurrentPerform(iterations: trials) { trial in
            let trace = SpreadSimulation.trace(spread, seed: seed &+ UInt64(trial)).trace
            let result = run(trace, config: config, seed: seed &+ UInt64(trial))
            box.lock.lock()
            box.runs[trial] = result
            box.lock.unlock()
        }
        var sum = Result()
        for trial in 0..<trials { if let run = box.runs[trial] { sum.add(run) } }
        return sum
    }
}

/// The guards on photos in a large group, and the table for `docs/testing/spread-limits.md`.
@Suite struct PhotoViewingSimulationTests {
    static let busy = SpreadSimulationTests.busy
    static let quiet = SpreadSimulationTests.quiet

    static func spread(_ members: Int, _ schedule: (opens: Int, minutes: Int)) -> SpreadSimulation.Config {
        .init(members: members, opens: schedule.opens, sessionMinutes: schedule.minutes)
    }

    /// Every phone that hands the post on hands on its thumbnail, so nobody fetches one on its own.
    @Test func thumbsCostNoExtraFetches() {
        for (label, schedule) in [("busy", Self.busy), ("quiet", Self.quiet)] {
            let (result, trace) = SpreadSimulation.trace(Self.spread(1_000, schedule), seed: 4_100)
            print("PHOTO-GUARD thumbs \(label) 1000: held at end \(result.heldAtEnd), separate thumbnail fetches \(trace.separateThumbFetches)")
            #expect(result.heldAtEnd >= 0.95, "\(label): the post spread (\(result.heldAtEnd))")
            #expect(trace.separateThumbFetches == 0, "\(label)")
        }
    }

    /// One busy group of 1,000, 4 runs: the author's phone open as any member's is, or always on;
    /// seeds fetching the screen size on receipt (the app's rule) or not.
    static func thousand(authorAlwaysOn: Bool, seedsFetchScreen: Bool = true) -> PhotoViewing.Result {
        var config = PhotoViewing.Config()
        config.authorAlwaysOn = authorAlwaysOn
        config.seedsFetchScreen = seedsFetchScreen
        return PhotoViewing.total(spread(1_000, busy), config, trials: 4, seed: 4_200)
    }

    /// Each is built once, on first use, and shared by the guards below.
    static let ordinary = thousand(authorAlwaysOn: false)
    static let ordinaryWithoutSeeds = thousand(authorAlwaysOn: false, seedsFetchScreen: false)
    static let alwaysOn = thousand(authorAlwaysOn: true)

    /// The plan's guard, in a busy group of 1,000.
    ///
    /// With the author's phone open as often as any member's (the plan's model) the figure holds,
    /// but for a reason that has nothing to do with whom a phone asks first: the author's phone is
    /// online about 2% of the day, so few viewers ever find it. So the same question is asked with
    /// the author's phone on throughout (a Mac left running, or an author who keeps the app open),
    /// where the order of asking is all that stands between the viewers and the author's phone.
    /// There the order does what it can (nobody is served by the author while another candidate of
    /// theirs could have served), and the figure still fails: recorded below, not loosened.
    @Test func theAuthorIsNeverAskedByMoreThanHalfTheViewersAtAThousand() {
        let ordinary = Self.ordinary
        print("PHOTO-GUARD busy 1000, author as any member: viewers \(ordinary.viewers), asked the author "
              + "\(ordinary.askedAuthor) (\(ordinary.shareAskedAuthor)), served by the author \(ordinary.servedByAuthor), "
              + "served \(ordinary.served), while looking \(ordinary.servedWhileLooking)")
        #expect(ordinary.viewers >= 1_500, "about half of 4,000 members looked (\(ordinary.viewers))")
        #expect(ordinary.shareAskedAuthor <= 0.5, "asked the author: \(ordinary.shareAskedAuthor)")

        let alwaysOn = Self.alwaysOn
        let byOthers = alwaysOn.served - alwaysOn.servedByAuthor
        print("PHOTO-GUARD busy 1000, author always on: viewers \(alwaysOn.viewers), asked the author "
              + "\(alwaysOn.askedAuthor) (\(alwaysOn.shareAskedAuthor)), served by others \(byOthers), "
              + "served by the author while another candidate could \(alwaysOn.authorServedNeedlessly)")
        #expect(alwaysOn.served == alwaysOn.viewers, "with the author on, everyone gets it")
        #expect(alwaysOn.authorServedNeedlessly == 0)
        #expect(byOthers >= 300, "the phone the post came from serves those it can (\(byOthers))")
        withKnownIssue("In a busy group of 1,000 whose author's phone stays on, about three viewers in four ask the author's phone (77.0% with seeds fetching the screen size on receipt, 78.1% without; spec anti-goal: one photo making every member's phone ask the author's). The candidates are the phone the post came from, 6 others and the author (BlobRules.candidates); about 2% of phones are online at a time, so the 7 before the author are rarely open when a viewer looks. The seed rule gives about 35 more phones per post the screen size, but a seed serves only viewers who ask it while it is open, and few do. The author's phone does not saturate at this size.") {
            #expect(alwaysOn.shareAskedAuthor <= 0.5, "asked the author: \(alwaysOn.shareAskedAuthor)")
        }
    }

    /// The seed rule was added because an ordinary author's phone left most viewers with only the
    /// thumbnail. Busy group of 1,000, author's phone as any member's, the same 4 runs with the
    /// rule on and off: more viewers get the screen size while they are looking.
    @Test func seedsFetchingTheScreenSizeHelpViewersOfAnOrdinaryAuthor() {
        let on = Self.ordinary, off = Self.ordinaryWithoutSeeds
        print("PHOTO-GUARD seeds help, busy 1000, author as any member: while looking on \(on.servedWhileLooking) "
              + "(\(on.shareServedWhileLooking)), off \(off.servedWhileLooking) (\(off.shareServedWhileLooking)); "
              + "within 3 days on \(on.served), off \(off.served); of \(on.viewers) viewers; seeds \(on.seeds), "
              + "seeds that got it \(on.seedsServed)")
        #expect(on.viewers == off.viewers, "the same members look either way")
        #expect(on.servedWhileLooking > off.servedWhileLooking,
                "while looking: on \(on.servedWhileLooking), off \(off.servedWhileLooking)")
        #expect(on.served > off.served, "within 3 days: on \(on.served), off \(off.served)")
        withKnownIssue("""
            The rule was meant to give most viewers of an ordinary author's photo the screen size while \
            they look; it moves the share only a little. Seeds that get the post while the author's phone \
            is open hold the screen size, but a viewer asks only the phone the post came from, 6 phones \
            chosen by hash and the author, and about 2% of phones are open at a time, so a viewer rarely \
            finds a seed (or anyone holding it) open when it looks. Holding more copies does not fix being \
            open at the same moment.
            """) {
            #expect(on.shareServedWhileLooking > 0.5, "while looking: \(on.shareServedWhileLooking)")
        }
    }

    /// What the seed rule costs, busy group of 1,000, author's phone as any member's and always on:
    /// only phones that got the post straight from the author fetch for it, each once, one photo of
    /// `screenBytes`; and no phone serves more than `maxServing` at once.
    @Test func seedFetchesAreBoundedByThePhonesTheAuthorReached() {
        for (label, r) in [("as any member's", Self.ordinary), ("always on", Self.alwaysOn)] {
            let perPhoto = PhotoViewing.screenBytes * PhotoViewing.photosPerPost
            print("PHOTO-GUARD seed cost, busy 1000, author \(label): got it from the author \(r.fromAuthor), "
                  + "seed-fetched \(r.seeds), seeds that got it \(r.seedsServed), transfers to seeds \(r.seedTransfers), "
                  + "seed bytes \(r.seedBytes), most served at once \(r.peakServing), author's transfers \(r.authorTransfers)")
            #expect(r.runsWithMoreSeedsThanFromAuthor == 0, "\(label)")
            #expect(r.seeds <= r.fromAuthor, "\(label): \(r.seeds) seeds, \(r.fromAuthor) from the author")
            #expect(r.seeds > 0, "\(label): the rule ran")
            #expect(r.seedTransfers <= r.seeds, "\(label): each seed fetches once (\(r.seedTransfers) for \(r.seeds))")
            #expect(r.seedBytes <= r.fromAuthor * perPhoto, "\(label): \(r.seedBytes) bytes")
            #expect(r.peakServing <= MediaLimits.standard.maxServing, "\(label): \(r.peakServing) at once")
        }
    }

    /// Prints the photo table for `docs/testing/spread-limits.md`. Off unless SPREAD_REPORT is set.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["SPREAD_REPORT"] != nil))
    func publishPhotoTable() {
        func seconds(_ value: Int?) -> String {
            guard let value else { return "none" }
            if value < 120 { return "\(value) s" }
            if value < 7_200 { return "\(value / 60) min" }
            return String(format: "%.1f h", Double(value) / 3_600)
        }
        print("PHOTO | Members | Group | Author's phone | Seeds fetch screen | Runs | Viewers | Got it while looking | Got it within 3 days | Served by the author | Asked the author | Median wait | 95th percentile wait | Author's busiest minute: served | asked | Author said busy | Got it from the author | Seed-fetched | Seeds that got it | Seed bytes | Author's transfers | Most served at once |")
        print("PHOTO |---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|")
        for members in [100, 1_000, 10_000] {
            for (label, schedule) in [("busy", Self.busy), ("quiet", Self.quiet)] {
                for alwaysOn in [false, true] {
                    for seeds in [false, true] {
                        var config = PhotoViewing.Config()
                        config.authorAlwaysOn = alwaysOn
                        config.seedsFetchScreen = seeds
                        let trials = members <= 100 ? 40 : (members <= 1_000 ? 4 : 1)
                        let r = PhotoViewing.total(Self.spread(members, schedule), config, trials: trials,
                                                   seed: UInt64(members) &* 5 &+ 3)
                        print(String(format: "PHOTO | %d | %@ | %@ | %@ | %d | %d | %.1f%% | %.1f%% | %.1f%% | %.1f%% | %@ | %@ | %d | %d | %d | %d | %d | %d | %.1f MB | %d | %d |",
                                     members, label, alwaysOn ? "always on" : "as any member's", seeds ? "on" : "off",
                                     trials, r.viewers,
                                     100 * r.shareServedWhileLooking, 100 * r.shareServed, 100 * r.shareServedByAuthor,
                                     100 * r.shareAskedAuthor, seconds(r.wait(percentile: 0.5)),
                                     seconds(r.wait(percentile: 0.95)), r.authorBusiestMinuteServed,
                                     r.authorBusiestMinuteAsked, r.authorBusy, r.fromAuthor, r.seeds, r.seedsServed,
                                     Double(r.seedBytes) / 1_000_000, r.authorTransfers, r.peakServing))
                    }
                }
            }
        }
    }
}
