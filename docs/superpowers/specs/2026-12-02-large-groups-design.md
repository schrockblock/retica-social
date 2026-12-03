# Large groups: design draft

Status: **decided on 2026-12-02; nothing built.** The owner chose approach B and answered the questions; see "Decisions" at the end, which overrides anything above it that it contradicts. The plan is `docs/superpowers/plans/2026-12-02-10-public-groups.md`.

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

## Decisions (2026-12-02)

The owner's answers, in their words where short:

1. Approach B: yes.
2. "Public groups should be visible on your profile."
3. "Anyone can send invites for public groups; similarly anyone can join public groups." Modelled on Facebook groups. A later round may add groups where people answer questions and are then admitted.
4. No size limit set by us; "see in practice where things start breaking."
5. The Friends limit should rise the same way.

The rest of this section is what those answers imply. Items marked **(my call)** were not asked or not answered and are open to correction.

### Public groups are a new kind of circle

Large groups are **public groups**. The private groups that exist today (owner adds friends, Accept or Decline, at most 64) stay exactly as they are. The person creating a group chooses Public or Private, and it cannot be changed afterwards **(my call)**: making a private group public would expose posts written for a closed list.

A public group differs from a private one in four ways:

| | Private group (today) | Public group |
|---|---|---|
| Who is in it | The list the owner signs | Whoever signed their own `join` and is not banned |
| Who may read | Listed members | Anyone |
| Who may post | Listed members | Anyone who joined and is not banned |
| Size | 64 | No limit set |

**Membership is self-signed.** Joining is a small `join` record signed by the joiner, in the group's scope. Leaving is the existing `leave` record. The newest of a person's own `join` and `leave` decides whether they are in. This removes the two roster problems in the table at the top: there is no whole-list roster to republish, and nobody needs the complete list to check a post, only that author's `join`. It also answers "tens of thousands needs membership cards": a `join` is the card.

**The owner's roster becomes the charter.** A public group still has an owner-signed `roster` record, with the same id rule as today (the id is derived from the owner and a nonce). It carries the name, and its member list names the **moderators**, at most 64, owner included. An empty list dissolves the group, as today.

**Removal is a ban.** The owner or a moderator signs a `ban` record naming a person; a later `ban` record with `lifted` set undoes it. A banned person's `join` no longer counts, their posts and comments in the group are hidden on every phone that has the ban, and new ones are refused. Bans are few, so every member holds all of them. Moderators cannot yet delete a single post without banning its author; that is left for a later round **(my call, including that moderators exist at all: the question of who besides the owner can remove was not answered)**.

**A phone works from a partial member list.** It keeps every `join` it has heard and fetches more in pages in the background. Nothing depends on the list being complete: seeds and forwards are chosen from the members a phone knows, and a post from an author whose `join` it lacks is held (as a post ahead of its roster is held today) while it asks the sender for that one `join`. Because of this, "anyone can recompute a record's seeds" in approach B above is dropped; a phone holding only a nudge pulls from the nudge's sender, then from any reachable member.

### Getting in

- **From a profile.** Joining or creating a public group also writes a `groupCard` record to my public log (group id, owner, nonce, name). Leaving retracts it. A profile shows a "Groups" section built from those cards, each with a Join button. There is no switch to hide a group from my profile this round **(my call)**.
- **By invitation.** Any member can invite from the group's page. An `invite` record goes to each chosen person in the two-person scope that friend requests already use. It appears in the recipient's Groups tab under the existing pending list as "<Name> invited you to <Group>", with Join and Decline. The picker offers my friends **(my call)**; everyone else is reached by the link below.
- **By link or QR code.** A group page shows a code holding the same four fields plus one member to fetch from. Scanning it lands in the same pending list.

Joining signs the `join`, writes the card, and fetches the charter, the bans, recent posts and the first pages of members from the person whose profile, invitation or code led there.

### Spread, for any circle above 64 participants

As approach B, with these additions:

| Record | Author sends to | Forwarded by a first-time receiver |
|---|---|---|
| Post, comment, reaction, retract | up to 32: interested people first, then by hash | 3 below 300 known members, 2 up to 1,000, 1 above |
| Charter (`roster`), `ban` | up to 32 | always 3 |
| `join`, `leave` | up to 8 | never; they travel by catch-up and on request |

A public group at or below 64 participants behaves as a private group does: everyone is sent everything.

Forwards are best effort and are not written to the outbox. A phone forwards at most 20 records per author per hour in one group **(my call)**; beyond that it still stores them. This is the bound on "any member can make everyone forward".

### Notifications **(my call; the banner question was not answered)**

In a public group above 64 participants: a banner for a post by one of my friends, for a comment on my post or on a post I commented on, and for an invitation. Nothing for joins, leaves or other people's posts. At or below 64, as a private group today.

### Where it breaks

No limit is coded. The plan's first task is a simulation that runs the real seed and forward functions under sleep schedules from 100 to 100,000 members and reports, for each size, coverage, packets per phone and stored bytes. Its results are published in `docs/testing/spread-limits.md`, and its small-size cases stay in the suite as the guard on per-phone traffic. What a real hub and real radios do at those sizes can only be learned on devices.

### Deferred to the next plan: Friends and private groups above 64

Friends is private, so it cannot use self-signed joins: reading must stay limited to a list the owner signs. Raising it needs the roster chain and paged member list described earlier in this document, and a rule for which friends get a banner when sending is bounded. That is a separate plan, written after public groups are built, since it reuses their spread and catch-up. Private groups above 64 come with it.

### Not in this round

Admission by answering questions; per-post deletion by moderators; hiding a group from my profile; a retention limit for old records in large groups; searching for groups by name (there is no directory: a group is found through a profile, an invitation or a code).

## Order of work

1. Spread functions and the simulation that sets their numbers.
2. Kernel: the `open` kind, `join`, `ban`, `groupCard`, `invite`, and authorization.
3. Then three lanes side by side: spread and catch-up in sync; the group, profile and invitation screens; notifications.
4. Whole-phone scenarios, the published limits, and the gaps that remain.
