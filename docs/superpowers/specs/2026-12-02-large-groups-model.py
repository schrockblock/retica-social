"""Rough model of record spread in a large circle whose members' phones are mostly asleep.

Not the app: a planning aid. One record is posted; we ask how many members have it by the end of
their first and second app sessions after the post, and what it cost in packets.

Model
- N members. Awake 07:00-23:00, each opens the app OPENS times per awake day (Poisson), SESSION
  minutes per open. A fraction ALWAYS_ON never sleep (a Mac left running).
- A packet addressed to a sleeping member waits in their push inbox and is ingested at next open.
- A member with the app open pulls at open and every REPULL minutes from up to PULL_PEERS members
  that are online right now; the pull succeeds if any of them holds the record.
- Strategies: full fan-out (author sends N-1 packets); seeds (author sends S packets, the rest
  pull); seeds + forward (each member that first gets the record while running sends d packets).
"""
import random
import sys

DAY = 1440
HORIZON = 3 * DAY
AWAKE_START, AWAKE_END = 7 * 60, 23 * 60
OPENS = 6
SESSION = 3
REPULL = 2
PULL_PEERS = 3


def sessions_for(rng, always_on):
    if always_on:
        return [(0, HORIZON)]
    out = []
    p = OPENS / float(AWAKE_END - AWAKE_START)
    t = 0
    while t < HORIZON:
        minute = t % DAY
        if AWAKE_START <= minute < AWAKE_END and rng.random() < p:
            out.append((t, t + SESSION))
            t += SESSION
        else:
            t += 1
    return out


def run(rng, n, seeds, forward, post_minute, always_on_fraction):
    always = [rng.random() < always_on_fraction for _ in range(n)]
    sessions = [sessions_for(rng, always[i]) for i in range(n)]
    author = 0
    # The author is online when posting.
    sessions[author] = sorted(sessions[author] + [(post_minute, post_minute + SESSION)])
    starts = {}
    online_at = [[] for _ in range(HORIZON + SESSION + 1)]
    for i, ss in enumerate(sessions):
        for (a, b) in ss:
            starts.setdefault(a, []).append(i)
            for t in range(a, min(b, HORIZON)):
                online_at[t].append(i)

    holder = [False] * n
    inbox = [False] * n
    sent = [0] * n
    got_at = [None] * n

    def online(i, t):
        return i in online_set

    def obtain(i, t):
        if holder[i]:
            return
        holder[i] = True
        got_at[i] = t
        if forward and i != author:
            for j in rng.sample(range(n), min(forward, n)):
                if j == i:
                    continue
                sent[i] += 1
                deliver(j, t)

    def deliver(j, t):
        if online(j, t):
            obtain(j, t)
        else:
            inbox[j] = True

    for t in range(post_minute, HORIZON):
        online_now = online_at[t]
        online_set = set(online_now)
        if t == post_minute:
            holder[author] = True
            got_at[author] = t
            if seeds is None:
                targets = [j for j in range(n) if j != author]
            else:
                targets = [j for j in rng.sample(range(1, n), min(seeds, n - 1))]
            for j in targets:
                sent[author] += 1
                deliver(j, t)
        for i in starts.get(t, []):
            if inbox[i]:
                obtain(i, t)
        for i in online_now:
            if holder[i]:
                continue
            begun = max(a for (a, b) in sessions[i] if a <= t < b)
            if (t - begun) % REPULL != 0:
                continue
            others = [j for j in online_now if j != i]
            if not others:
                continue
            for j in rng.sample(others, min(PULL_PEERS, len(others))):
                if holder[j]:
                    obtain(i, t)
                    break

    first = second = looked1 = looked2 = 0
    for i in range(1, n):
        if always[i]:
            continue
        later = [(a, b) for (a, b) in sessions[i] if a > post_minute]
        if len(later) >= 1:
            looked1 += 1
            if got_at[i] is not None and got_at[i] < later[0][1]:
                first += 1
        if len(later) >= 2:
            looked2 += 1
            if got_at[i] is not None and got_at[i] < later[1][1]:
                second += 1
    return {
        "first": first / float(max(1, looked1)),
        "second": second / float(max(1, looked2)),
        "held72": sum(holder) / float(n),
        "author": sent[author],
        "max_other": max(sent[1:]) if n > 1 else 0,
        "total": sum(sent),
    }


def average(rows):
    return {k: sum(r[k] for r in rows) / float(len(rows)) for k in rows[0]}


def main():
    global OPENS, SESSION
    if len(sys.argv) == 3:
        OPENS = int(sys.argv[1])
        SESSION = int(sys.argv[2])
    print("opens per day %d, session %d min" % (OPENS, SESSION))
    rng = random.Random(20261202)
    strategies = [
        ("full fan-out", None, 0),
        ("16 seeds", 16, 0),
        ("32 seeds", 32, 0),
        ("32 seeds + fwd 2", 32, 2),
        ("32 seeds + fwd 4", 32, 4),
        ("16 seeds + fwd 3", 16, 3),
    ]
    for label, post_minute, always_on in [
        ("post at 12:00, no always-on members", 12 * 60, 0.0),
        ("post at 22:45, no always-on members", 22 * 60 + 45, 0.0),
        ("post at 22:45, 1% always-on members", 22 * 60 + 45, 0.01),
    ]:
        print("== %s ==" % label)
        print("%-6s %-18s %7s %7s %7s %7s %9s %8s" % (
            "N", "strategy", "1st", "2nd", "72h", "author", "max other", "total"))
        for n in (100, 300, 1000, 3000):
            trials = 12 if n <= 300 else (6 if n == 1000 else 3)
            for name, seeds, forward in strategies:
                rows = [run(rng, n, seeds, forward, post_minute, always_on) for _ in range(trials)]
                a = average(rows)
                print("%-6d %-18s %6.0f%% %6.0f%% %6.0f%% %7.0f %9.0f %8.0f" % (
                    n, name, 100 * a["first"], 100 * a["second"], 100 * a["held72"],
                    a["author"], a["max_other"], a["total"]))
        print("")
        sys.stdout.flush()


if __name__ == "__main__":
    main()
