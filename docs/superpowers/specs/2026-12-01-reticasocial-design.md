# ReticaSocial design

Date: 2026-12-01. Status: drafted by Claude from the owner's brief; the owner asked for plans and a start on implementation in the same request, so the calls marked **(call)** below have not been individually confirmed.

## Intent

A social network that runs on Reticulum with no server holding anyone's posts. It should feel like early Facebook to someone who has used Facebook: a profile, a chronological feed, friend requests, groups. Every post is addressed to an audience, in the manner of Google+ Circles, because on Reticulum a post really is sent to a list of identities and the product should make that visible instead of hiding it.

The app shares its Reticulum identity with ReticaMsgr and Nbhd. Messaging stays in ReticaMsgr.

## Goals

- Post to one of three audiences: **Public** (anyone who has my ID), **Friends** (mutual, both agreed), or a **group/circle** I belong to (a list of IDs).
- Profiles, a chronological feed, friend requests, groups, comments and reactions.
- Friend requests by scanning an ID QR code, or by picking a person from a group's member list, a comment thread or a friend's friends list.
- Posts travel on the app's own Reticulum destination, not LXMF. Each post goes out to each member of its audience.
- Push wake-ups through the Gaefu hub for that destination, with a notification service extension that decides whether to show a banner.
- iOS and macOS from one target. TCA for all state. ReTiCA for all networking.

## Non-goals

- Direct messaging (ReticaMsgr does it).
- A ranking algorithm, ads, suggestions, "people you may know".
- Hiding a post's content from members of its audience, or forward secrecy for posts at rest. Transport encryption is Reticulum's. Sealed posts are a later option.
- Interop with other Reticulum clients. No other client speaks this protocol.
- visionOS **(call)**: the stub lists it, ReTiCA does not declare it; removed from supported platforms.

## Anti-goals

- A post reaching someone outside its audience because a peer served it carelessly.
- Minting a new identity when the shared one exists, or overwriting the shared one.
- A feed that reorders itself. Order is by the author's timestamp, newest first, and nothing else.
- Touching `lxmf.delivery`. That destination belongs to ReticaMsgr.

## Constraints found in the sibling projects

- ReTiCA can send only to an announced SINGLE destination. There is no group or broadcast send, so every audience is a fan-out of unicast packets.
- One packet carries at most 383 bytes of encrypted payload. Anything larger needs a Link (request/response, or a Resource).
- Two phones are rarely online at the same moment. A backgrounded app closes its hub socket; the hub then forwards single packets inside an APNs push. A Link request to a sleeping phone produces at best a wake-up, not an answer.
- The Gaefu hub pushes only for bundle ids and aspect sets on its allow-list. **The owner must add `co.lithobyte.ReticaSocial` and aspects `["reticasocial","sync"]` on Gaefu's rns-push.**
- The notification-filtering entitlement is requested per extension from Apple. The code assumes it is granted; the entitlement key ships commented out, as in ReticaMsgr, until it is.
- Nbhd's kernel must be built as static products, and a hosted test bundle must link none of them.
- The stub uses Xcode 27's new `project.xcproj` format. No sibling project uses it, so adding targets (extension, tests) has no precedent to copy and must be verified by building.

## Approaches considered

**A. LXMF fan-out, as ReticaMsgr groups do.** Each post is an LXMF message per recipient, with custom fields. It gets retries, propagation-node storage and push for free. Rejected: the owner asked for dissemination separate from LXMF; posts would arrive in ReticaMsgr's inbox on the shared `lxmf.delivery` destination; and a post has no natural home for late joiners, comments or edits.

**B. Nudge-then-pull signed logs, as Nbhd does.** Records are self-certifying signed JSON. Publishing sends each audience member a small signed nudge; the recipient pulls what it lacks over a Link with a have-set exchange. Robust and already built, but a pull needs the serving phone awake, and a friend's phone usually is not.

**C. (chosen) B plus inline delivery and audience-wide serving.** Same signed logs and have-set sync as Nbhd, with two changes that fit a social network:

1. A record that fits in one packet rides inside the nudge. A short text post, a friend request, a reaction or a comment then arrives complete in the push itself, with no pull and no need for the author to be awake.
2. Any member of an audience may serve that audience's records to any other member. A long post or a photo that missed inline delivery is fetched from whichever friend or group member is reachable, not only from its author.

C is chosen because it turns Reticulum's peculiarity (you can only ever send to a list of identities, and they are mostly asleep) into the product's central idea: every audience is a circle, and a circle carries its own posts.

## The model

### Identity and address

The identity is the shared keychain item (service `reticulum.identity`, access group `HK6WSAR793.co.lithobyte.reticulum.identity`). The app never mints one if any local data exists, and refuses to run if the stored identity was swapped (anchor check), exactly as Nbhd and ReticaMsgr do.

The app's destination is `reticasocial.sync` (app name `reticasocial`, aspect `sync`), SINGLE, derived from the identity. A person's ID, as shown in a QR code, is ReticaMsgr's `lxma://<lxmf address>:<public key>` URI **(call)**, so one QR code works in both apps; ReticaSocial derives the `reticasocial.sync` hash from the public key.

Bundle id `co.lithobyte.ReticaSocial` **(call)**, app group `group.co.lithobyte.ReticaSocial`.

### Records

Everything a person does is a `SignedRecord<Body>`: author, author public key, scope, issued-at, body, signature; id is the SHA-256 of the signed preamble. Copied from Nbhd's `SignedRecord`, with Nbhd's `community` and `topic` replaced by a single `scope`.

Record kinds:

| Kind | Scope | Meaning |
|---|---|---|
| `profile` | author's public | Display name, bio, avatar blob id. Latest wins. |
| `post` | an audience | Text, optional blob ids. |
| `comment` | the post's audience | Text, parent post id. |
| `reaction` | the post's audience | Emoji, target id. Latest per author wins; empty removes. |
| `retract` | same as target | Author deletes their own post, comment or reaction. |
| `friendRequest` | direct to one person | Asks for friendship. |
| `friendAccept` | direct to one person | Agrees. Friendship exists when both records exist. |
| `unfriend` | direct to one person | Ends it. |
| `roster` | a circle | Full member list, name, revision. Signed by the circle's owner. |
| `leave` | a circle | A member leaves; the owner answers with a new roster. |

### Audiences are circles

A **scope** is one of:

- `public(author)`: the author's public log. Anyone may read it.
- `circle(id)`: a circle, with a roster.
- `direct(a, b)`: the two-person log for friend requests between a and b.

A **circle** has an id (16 random bytes), an owner, a name, a kind and a revisioned roster of identity hashes. Kinds:

- **Friends**: one per person, created automatically, owned by them, and kept equal to their set of mutual friends. Only the owner posts to it. Its roster is what a friend sees as "my friends list".
- **Group**: created by someone, who is its admin. Every member may post. The admin invites, removes and renames; anyone may leave. A roster applies only if signed by the owner with a strictly higher revision, as in ReticaMsgr groups. The owner is checkable from the circle's id: a group's id is the first 16 bytes of SHA256("circle" ‖ owner ‖ nonce), with the nonce carried in the roster, and a Friends circle's id is derived from its owner alone. A roster whose id does not match its author is rejected and never stored, so nobody can claim a circle by getting a roster in first.
- **Personal circle** (later plan): owner-only posting to a hand-picked subset, such as "Family". Mechanically a Friends circle with a different roster.

"Friends" being a circle is the point: posting to friends, posting to a group and posting to family are one mechanism, and the composer's audience picker lists Public, Friends, then each circle.

Rosters are distributed to their members. That is what lets a member see the friends list or the group's members, send any of them a friend request, comment to the same audience as the post, and serve the circle's posts to another member.

### Dissemination

Publishing a record:

1. Sign it, store it, show it.
2. Work out the recipients: the circle's roster minus me; for `direct`, the other person; for `public`, my friends (followers are a later plan), or for my answer in someone else's public log, them and, if I am their friend, their other friends.
3. For each recipient, send one packet to their `reticasocial.sync` destination. The packet holds the whole record if it fits (**inline**), otherwise a **nudge**: scope, record id, sender, signature. Each is signed for that recipient, as Nbhd's nudge v2 is.
4. Recipients with no known path are queued; a path request goes out; the queue drains on `pathLearned`, on reconnect and on launch.

Receiving:

- Inline record: verify, check the author may write to that scope, store, show.
- Nudge: schedule a coalesced pull of that scope from the sender. If the pull fails, retry with backoff and try other members of the scope.

Pulling (anti-entropy), over a Link with identify, request path `reticasocial/sync`:

- Request: scope plus the ids I already hold in it (bounded by a time window so the set stays small).
- Reply: the records I lack, capped under 1 MB.
- Runs after a nudge, when a peer becomes reachable, when the transport comes online, and every 10 minutes while in the foreground.

**Authorization, the one rule that must hold.** A node serves a record to an identified requester only if the record's scope is `public`, or the requester is in the newest roster the node holds for that circle, or the requester is a party to that `direct` scope. A node accepts a record only if its signature verifies and its author may write to its scope: the owner for a Friends circle or a roster; any roster member for a group; the author for their own public log, where anyone else may only comment, react, or take back their own comment (changed 2026-12-16); either party for `direct`. Unidentified Links get public records only.

### Feed

The feed is every post in a scope I can read (my friends' Friends circles, my groups, public logs of people I follow or am friends with, and my own posts), ordered by the author's `issuedAt`, newest first. A timestamp later than the moment of receipt is clamped to the receipt time so a wrong clock cannot pin a post to the top.

A profile page shows that person's profile record and their posts that I am allowed to see, in the same order.

### Friend requests

Three ways in, one mechanism. Each yields an identity hash, and usually a public key:

- Scan a QR code (public key included).
- Tap a person in a group's member list, a comment thread or a friend's friends list (identity hash known; the public key comes from a record they authored or from their announce).

Sending writes a `friendRequest` in `direct(me, them)` and delivers it inline. The recipient sees it under Requests and accepts or ignores. Accepting writes `friendAccept`; both sides then add each other to their Friends circle and publish a new roster. `unfriend` removes and republishes. Ignored requests stay pending and silent. Blocking a person drops their records and nudges on arrival.

### Push

The app registers with the Gaefu hub (`gaefu.ddns.net:4242`, hub `ef92bcaeb90947a9fc2228affabdce13`) through ReTiCAPush's `PushFeature`, with aspects `["reticasocial","sync"]`. On background it closes the hub socket so the hub goes dormant and pushes.

The notification service extension links only an extension-safe module (no TCA, no SQLite). It stashes the pushed packets in the app-group inbox, decrypts those addressed to my `reticasocial.sync`, and consults a snapshot file the app writes (friends, circles, blocked people, names, mute settings) to decide:

- inline post, comment, or friend request from someone allowed: a banner naming them ("Ada posted in Hill Street: …");
- nudge only: a banner without content ("Ada posted in Hill Street");
- blocked, unknown, a reaction, a roster, or anything malformed: no banner (this is what the filtering entitlement is for).

When the app next runs it drains the inbox into the mesh, which handles the packets as if they had arrived live.

### Storage

sqlite-data (GRDB). One `records` table holding raw signed bytes with scope, kind, author and issued-at columns; a `circles` table and a `circleMembers` table derived from rosters; `blobs` on disk. State shown in the UI is rebuilt from records by pure folds, as in Nbhd. The database lives in Application Support, not the app group; the extension never opens it.

## Structure

One Xcode app target (iOS and macOS), one notification service extension, and one local package `Packages/SocialKernel` holding everything else as static products:

| Module | Holds | May import |
|---|---|---|
| `SocialNotify` | Config constants, sync destination, packet wire format, pushed-packet decoding, banner decision | ReTiCA, ReTiCAKeychain, ReTiCAPushCore |
| `SocialKernel` | SignedRecord, canonical JSON, signer, record bodies, scopes, circle and friendship folds, authorization, have-set sync, `MeshClient` facade | SocialNotify, ReTiCA, TCA |
| `SocialMesh` | Live bridge from `MeshClient` to ReTiCA's `TransportEndpoint` | SocialKernel, ReTiCANode, ReTiCATransport, ReTiCAInterfaces |
| `SocialMeshTestSupport` | In-memory fabric of `MeshClient`s | SocialKernel |
| `SocialStore` | Database, record store dependency, identity keychain, launch policy | SocialKernel, sqlite-data, ReTiCAKeychain |
| `SocialPush` | `PushFeature` configuration, snapshot writer | SocialNotify, ReTiCAPush |
| `SocialFeatures` | TCA reducers: app root, onboarding, feed, composer, profile, friends, circles, settings, sync coordinator | all of the above except SocialMesh |
| `SocialUI` | SwiftUI views for the reducers | SocialFeatures |

The app target composes them (runtime, app delegate, scene phase) and is the only place `SocialMesh` is installed.

Code is copied from Nbhd and adapted, not shared, because Nbhd's kernel is shaped around communities and governance. Extracting a common pod from the two is worth doing once this protocol settles, and is not part of this work.

## Testing

Per `ReTiCA/docs/testing-philosophy.md`. Scenario tests run real reducers and the real store over the in-memory fabric, one "phone" per person, and assert what the person sees. The scenario matrix for the audience rule is written before the tests: for each audience kind, a reader inside it, a reader outside it, a reader removed from it after the post, and a reader added after the post; for each, inline and pulled delivery. Each test is proven able to fail by mutating production code, per the owner's standing three-step rule.

What the in-memory fabric does not model: packet size limits enforced by the wire (the inline/nudge split is unit-tested against the 383-byte limit instead), real Link timing, the hub's dormant-interface behaviour, and APNs. A later plan adds a harness over ReTiCA's real TCP interface with simulated sockets, as Nbhd's `NeighbourhoodWorld` does.

## Known limits accepted for the first version

- A record too big for one packet reaches a sleeping phone only as a contentless banner; the content arrives when that phone next runs and some member of the audience is reachable.
- Fan-out costs one packet per audience member per record. Circles are capped at 64 members **(call)**.
- Public posts are pushed only to friends. Anyone else with the ID sees them when they open the profile and the author, or a mutual contact holding the public log, is reachable. Following with push is a later plan.
- A member removed from a circle keeps what they already received.
- No edit; retract and repost.

## Left to the builder

Exact wire layout of the inline packet and nudge within 383 bytes; the have-set time window; retry timings (start from Nbhd's); table columns beyond those named; view layout within "looks like early Facebook": a top composer box, cards with avatar, name, audience badge and time, and tabs for Feed, Friends, Groups and Me.

## Plans

In `docs/superpowers/plans/`, in dependency order. Plans 3 and 4 can run side by side.

1. `2026-12-01-01-foundation.md`: project settings, package, kernel records, shared identity, store, app shell.
2. `2026-12-01-02-sync-kernel.md`: packet wire format, `MeshClient` facade, in-memory fabric, circles, authorization, `SyncFeature`, audience scenarios.
3. `2026-12-01-03-live-mesh.md`: the ReTiCA bridge, relay settings, app wiring, background and foreground.
4. `2026-12-01-04-profiles-and-friends.md`: friendship fold, QR show and scan, friend requests, Friends circle, profile.
5. `2026-12-01-05-posts-and-feed.md`: composer with audience picker, feed, comments, reactions, retract, profile timeline.
6. `2026-12-01-06-groups.md`: create, add, remove, rename, leave, group feed, member list.
7. `2026-12-01-07-push.md`: registration, snapshot, banner decision, notification service extension.

Not yet planned: photos and blobs, personal circles, follow with push, blocking screens, a scenario harness over ReTiCA's real TCP interface, sealed posts, a "Message" button that opens ReticaMsgr (it registers no URL scheme today).
