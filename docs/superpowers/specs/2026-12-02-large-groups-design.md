# Large groups: design draft

Status: **draft for a decision.** Nothing here is built. It lays out three ways to grow groups past 64 members, recommends one, and lists the questions only the owner can answer.

## Why 64 is the limit today

Three things grow with the member count, and each one breaks somewhere above a few dozen members.

| What | Today | At 1,000 members |
|---|---|---|
| Fan-out | The author's phone sends one packet per member per record | 999 packets per post, comment or reaction, from one phone |
| Roster | Every change republishes the whole member list in one owner-signed record | A 33 KB record for each add or remove |
| Catch-up | A pull lists every record id I hold from the last 30 days | Tens of thousands of ids in one request |

A fourth limit is not technical: the owner can only add their own friends, and Friends is capped at 63. So there is currently no way to *fill* a large group. See "Questions for the owner".

## The fact that shapes everything: phones are asleep

A phone serves pulls and forwards records only while the app is open. In a group where each member opens the app a few times a day for a few minutes, about 1 in 100 members is online at any moment.

What reaches a sleeping phone is a single packet sent through the push hub: it waits in the phone's notification inbox and is read at the next open. A record that fits one packet (383 bytes: short posts, comments, reactions) arrives whole that way. A longer one arrives as a nudge, and the phone must then pull it from someone who is online.

So "eventually consistent" here means: a record spreads through whoever is online, and through inboxes, and a member has it by the time they next look, or the look after.

## Approaches

### A. Cells

Split the group into fixed subsets of about 64 ("cells"), assigned by hashing each member id. Inside a cell, everything works as a circle does today. Each record also goes to one or two "bridge" members of every other cell, who fan it out inside theirs.

- For: reuses today's circle code almost unchanged inside a cell. Easy to picture.
- Against: a bridge is a phone, and it is asleep. Its whole cell waits until it opens the app. A bridge also pays 63 forwards per record. Adding redundancy (more bridges) multiplies traffic. Cells need rebalancing as members come and go.

### B. Seeds, pull, and a small forward (recommended)

Every record goes from its author to a small bounded set, and spreads from there.

1. **Seeds.** The author sends the record to at most 32 members: first the people it is *for* (my friends in the group; for a comment, the post's author and earlier commenters), then members picked by hashing the record id against the roster. Anyone can recompute a record's seeds, so a phone holding only a nudge knows whom to ask.
2. **Forward.** A member who gets a record for the first time while their app is open sends it on to 2 or 3 members picked the same way. This plants it in more inboxes.
3. **Pull.** When the app opens, and every few minutes while it stays open, it reconciles each large group with a few members who are online, using compact digests (below).

No device ever sends more than 32 packets for its own record or 3 for someone else's, whatever the group size.

- For: bounded cost per device; no member is special, so no single sleeping phone blocks anyone; small circles keep today's behaviour and the two modes interoperate, because receiving is unchanged.
- Against: total traffic is higher than direct fan-out (about 2 to 3 packets per member instead of 1), spread across everyone. Delivery is probabilistic, not guaranteed, in quiet mid-sized groups.

### C. Seeds and pull only

As B without step 2. Lowest traffic by far (32 packets per record in total).

- For: cheapest.
- Against: in a quiet group, a member who opens the app often finds nobody online who has the record.

### What the model says

A rough model (`2026-12-02-large-groups-model.py`, next to this file) posts one record and asks what share of members have it by the end of their first and second app sessions afterwards. It is a planning aid, not the app; its optimism is listed below.

Busy group (6 opens a day, 3 minutes each), posted at noon:

| Members | Strategy | Have it at first look | Second look | Author sends | Most any other phone sends | Packets in total |
|---|---|---|---|---|---|---|
| 100 | Full fan-out (today) | 100% | 100% | 99 | 0 | 99 |
| 100 | C: 32 seeds | 92% | 99% | 32 | 0 | 32 |
| 100 | B: 32 seeds, forward 2 | 98% | 100% | 32 | 2 | 228 |
| 1,000 | Full fan-out | 100% | 100% | 999 | 0 | 999 |
| 1,000 | C: 32 seeds | 100% | 100% | 32 | 0 | 32 |
| 1,000 | B: 32 seeds, forward 2 | 100% | 100% | 32 | 2 | 2,029 |

Quiet group (2 opens a day, 2 minutes each), posted at noon:

| Members | Strategy | First look | Second look | After 3 days |
|---|---|---|---|---|
| 100 | C: 32 seeds | 43% | 55% | 80% |
| 100 | B: 32 seeds, forward 2 | 74% | 88% | 98% |
| 100 | B: 32 seeds, forward 4 | 82% | 95% | 99% |
| 300 | C: 32 seeds | 42% | 68% | 95% |
| 300 | B: 32 seeds, forward 2 | 73% | 93% | 99% |
| 1,000 | C: 32 seeds | 85% | 99% | 100% |
| 1,000 | B: 32 seeds, forward 2 | 92% | 100% | 99% |
| 3,000 | C: 32 seeds | 99% | 100% | 100% |

Quiet group of 100, posted at 22:45, with **one member's Mac left running**: C reaches 90 to 94% at first look, up from 45%.

What I take from it:

- Large and busy groups are the easy case. There is nearly always someone online who has the record. The more members, the better it works.
- Quiet groups of 100 to 300 are the hard case. Forwarding is what rescues them, and C alone is not good enough there.
- One always-on member (the macOS app left open) does more than any tuning. Nothing special is needed for it: it is a member that happens to be awake.
- Past roughly 1,000 active members, forwarding buys little. The forward count can shrink as the group grows.

What the model leaves out, all of which make reality worse than the tables: every record fits one packet (a long post needs a live pull from a holder); every push arrives; any two online phones can reach each other at once; everyone is in one time zone; nobody posts while a thousand others do.

## Recommendation

Approach B, with these rules:

- **A circle is "large" above 64 members.** At or below that, nothing changes: full fan-out, everyone notified, as today. Senders decide from the roster they hold; brief disagreement is harmless.
- **Seeds: at most 32. Forward: 3 below 300 members, 2 up to 1,000, 1 above.** These are starting values; the plan's first task is a simulation of the real reducers (not this Python model) that sets them.
- **Rosters and removals are the exception:** they are forwarded by everyone who gets them, always, because a late removal is a privacy problem and a late post is not.

### The other three pieces it needs

**Rosters as a chain of changes.** The owner signs small records: "revision 41: add these, remove those", each naming the hash of the revision before it. A new member fetches the member list as signed pages of about 128 ids. Every member still ends up holding the full list (16 KB for 1,000), which is what authorizing a post or a pull needs. A post from someone whose add I have not seen yet is held until the roster catches up, as today.

**Catch-up by digest.** Instead of listing every id, a pull sends one small digest per day for the last 30 days (about 1 KB). The other side answers with the ids for the days that differ, and the records follow. Small scopes keep today's request.

**Notifications by interest.** In a large group a banner for every post is neither affordable nor wanted. A post produces a banner for the author's friends in the group; a comment for the post's author and earlier commenters. These are exactly the people the author's phone sends to first, so the banner arrives with the seed packet. Everyone else sees the post when they open the app.

### What gets weaker, stated plainly

- **Removal is not instant.** Until a removal reaches a member, that member will still serve the removed person. Flooding roster changes shortens this; it cannot remove it.
- **Delivery is likely, not certain.** A quiet mid-sized group will sometimes show a post a look or two late.
- **Any member can make everyone forward.** A member who posts constantly costs every phone packets. Large groups need a per-author rate limit on the receiving side.
- **A thousand phones hold the group's posts in the clear.** That is already true of 64; it is more true of 1,000.

## Questions for the owner

1. **How do people get into a large group?** Today only the owner adds, and only from their own 63 friends. Options: an invite code or QR that lets the holder join; members inviting their own friends; requests to join that the owner approves. This decides more about the build than anything above.
2. **Who besides the owner can add and remove?** A 1,000-member group whose owner is offline for a week cannot remove anyone. The roster chain can allow admins the owner names; it is cheaper to design in now than to add later.
3. **How large?** The roster chain above is comfortable to a few thousand. Tens of thousands needs signed membership cards instead of everyone holding the whole list, which is a different design.
4. **Should the Friends limit rise the same way?** Friends is a circle, so the mechanism applies. The catch is banners: every friend is "interested" in a Friends post, so bounded sending means only some friends get a banner. That may want a "close friends" notion.
5. **Is the banner rule right?** Friends' posts and replies to you only, in large groups.

## Order of work, once decided

1. A simulation of the real sync reducers under sleep schedules, in the test suite, to set seeds and forward counts and to act as the guard on per-device traffic.
2. Roster chain and paged member list (replaces whole-list rosters; nothing has shipped, so no migration).
3. Seed selection and forwarding in `SyncFeature`; the durable outbox already retries what is owed.
4. Digest catch-up.
5. Interest-based banners in the notification judge and snapshot.
6. Joining (per question 1), then admins (per question 2).
7. Per-author rate limits; a retention limit for large groups' old records.
