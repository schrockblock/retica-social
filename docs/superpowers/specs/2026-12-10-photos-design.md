# Photos design

Status: approved by the owner as written (2026-12-10). Items marked **(call)** were my choices, accepted with that approval.

## Intent

Posts should carry photos. A feed must show something for every photo the moment its post arrives, sharpen it without anyone tapping, and fetch the large version only when someone looks closely. Reticulum is built for low bandwidth, so every byte moved should be one somebody is about to look at.

## Decided by the owner

- The app is designed for TCP links. A slower link is a special case, handled when it comes up.
- Each photo is stored as separate, independently fetched tiers (approach A below).
- The design must leave room to offer the untouched original in a later feature.

## Goals

- A photo post shows a blurred placeholder at the right shape as soon as the post is known, with no extra fetch.
- A thumbnail replaces the placeholder without a tap, normally in the same round trip that brought the post.
- A screen-size version loads when the post is on screen; a full-size version loads when the photo is opened.
- Every tier is checked against a hash in the signed post, so any phone that holds a tier can serve it and no phone can substitute another picture.
- A photo is served only to someone allowed to read its post.
- Location and other camera metadata never leave the author's phone.

## Non-goals

- Video and audio. They are a later round on the same blob machinery **(call)**.
- Photos on comments, and profile pictures. `ProfileBody.avatarBlob` stays unused this round **(call)**.
- The untouched original. Room is left for it (see "Room for the original").
- Editing, filters, captions per photo, alt text.
- Hiding a photo's content from members of its audience. As with post text, transport encryption is Reticulum's; tiers are not separately encrypted.
- A data-saver mode for slow links.

## Anti-goals

- A feed that fetches large files nobody opens.
- A post that is held back while its photos upload. There is no upload: the post goes out at once and readers fetch tiers from whoever holds them.
- One photo in a large public group making every member's phone ask the author's phone.

## Constraints found in the code

- A record that fits 383 bytes travels in one packet (`SyncPacket.inline`); a larger one is a nudge and a pull. A photo post is usually larger, so it is usually pulled.
- A sync reply is capped under 1,000,000 bytes (`SyncReplyCap.swift`), because ReTiCA sends a Link response as one unsplit Resource and Python Reticulum refuses those above about 1 MiB.
- Nbhd already moves files of up to 25 MiB: a Link request names the blob, the reply offers its size, and the bytes follow as a Resource on the same link (`NbhdMesh/MeshClientLive.swift`, `fetchBlob`, `serveBlobs`, `BlobFetchError`). Copy this.
- `PostBody` already has `blobs: [Data]`, always empty so far. The main design names "`blobs` on disk" as storage.
- A node serves a record only to a requester allowed to read its scope (`Authorization.mayRead`). Photos must follow the same rule.
- In large public groups a post is seeded to at most 32 phones and forwarded (`Spread.swift`). Photos must not undo that budget.

## Approaches considered

| | How | Why not, or why |
|---|---|---|
| A. Separate tiers | Each photo is encoded three times; each encoding is its own blob, named by hash in the post. | Chosen. Every tier is one plain transfer, wholly held or not, verifiable, and servable by any holder. Costs about 20% more bytes for someone who fetches all three. |
| B. One progressive file | One progressive image fetched in byte ranges. | Smooth sharpening and no repeated bytes, but partial data needs a hash tree to verify, and a half-held file is hard for other phones to serve. |
| C. Tiers plus a chunked original | A, and the original in resumable chunks. | Originals are several MB each; storing and serving them on phones is a feature of its own. Left open, not built. |

## The model

### Tiers

Each photo is re-encoded on the author's phone into three JPEG files **(call: JPEG, because every platform decodes it; each tier carries a media type so this can change)**. Orientation is applied to the pixels and all metadata is dropped.

| Tier | Longest side | Byte cap | Fetched |
|---|---|---|---|
| `thumb` | 320 px | 20,000 | with the post |
| `screen` | 1,600 px | 300,000 | when the post is on screen |
| `full` | 2,560 px | 1,000,000 | when the photo is opened |

All sizes and caps are **(call)**. The encoder lowers quality, then size, until a tier fits its cap. A source smaller than a tier's size is not enlarged; a tier that would equal the one below it is left out.

The placeholder is a ThumbHash (about 25 bytes, a public-domain algorithm small enough to port) **(call)**. With the photo's width and height it lets the feed lay the post out and paint a blurred version before any fetch.

### What the post carries

`PostBody` gains an optional `media` array, absent from the JSON when empty so a text post encodes exactly as today. `blobs` stays in the type and stays empty.

One entry per photo, at most 10 per post **(call)**:

- `w`, `h`: pixel size of the `full` tier (the largest tier present).
- `ph`: the placeholder bytes.
- `tiers`: a list of `{name, hash, size, type}`. `hash` is the SHA-256 of the tier's bytes and is its blob id. `type` is the media type.

A reader ignores tier names it does not know and uses the ones it does. A post with media may have empty text; a post needs text or at least one photo.

The whole post is signed as now, so the hashes, sizes and placeholder cannot be changed by anyone who relays it.

### Blobs

A blob is a file named by the SHA-256 of its bytes, kept under Application Support, with a row recording its size, tier, which records refer to it, whether I authored it, and when it was last shown.

The mesh client gains Nbhd's two verbs:

- `fetchBlob(id, from, maxBytes, progress)`: over an identified Link to the peer's `reticasocial.sync`, request path `reticasocial/blob`. The request names the blob id and the record that refers to it. The peer's reply offers a size or refuses; the bytes follow as a Resource. The receiver rejects an offer above the tier's signed size, and rejects bytes whose hash is not the id.
- `serveBlobs(provider)`: the provider returns the bytes only if this phone holds the blob, holds the named record, that record is not retracted and does refer to the blob, and the requester may read that record's scope. Anything else is the same refusal, so a refusal reveals nothing. An unidentified Link is served only blobs of public records.

A phone serves at most 4 blob transfers at once **(call)** and answers the rest "busy". Busy and "not held" are quick, so the requester moves on to the next candidate.

### Getting the thumbnail with the post

`SyncRequest` gains an optional `thumbs: true`. A responder that sees it appends the `thumb` blobs it holds for the records it is returning, in an optional `SyncReply.blobs` list, as long as the reply stays under the cap. Records always come first: thumbnails only use room that is left. A thumbnail that did not fit, or that the responder did not hold, is fetched as a blob.

A photo post is always over 383 bytes (one photo with one tier already is), so it never travels inline: it arrives as a nudge and a pull, including when it is forwarded in a large group, and every such pull asks for thumbnails. Thumbnails therefore spread with the post, hop by hop.

### When each tier is fetched

- `thumb`: as soon as the post is stored, whether or not it is on screen.
- `screen`: when the post comes on screen, and for the next two photo posts below it **(call)**.
- `full`: when the photo is opened in the viewer.

A fetch in flight for a post that has scrolled away is allowed to finish; nothing new is started for it. Each tier is shown as soon as it is verified, over the one below.

### Whom to ask

Candidates, in order, skipping anyone blocked or with no path:

1. the peer the post came from (it may hold the thumbnail, and in a large group it is usually not the author);
2. up to 6 other people who may read the post's scope, in an order that differs per phone (Nbhd's rotation);
3. the author.

In a scope of 64 or fewer the author is tried first instead **(call)**: it certainly holds the file and the load is small. A failed tier is retried with backoff, and again when a candidate becomes reachable or the transport comes online.

Everyone who has fetched a tier serves it, so in a large group a photo spreads through the phones that looked at it, the way the post did.

For `screen` and `full` in a large group, the only limit on the author's phone is the 4 transfers at once **(call)**. Early viewers will mostly reach the author, because few others hold the tier yet; later viewers find it nearer. No total is promised. This follows the owner's rule for large groups: set no limit, measure, and record where it strains. If the simulation shows the author's phone saturating, the next step is for the 32 seeds to fetch `screen` on receipt.

### Seeds fetch `screen` on receipt (added 2026-12-11, approved by the owner)

The simulation showed it: at 1,000 members an always-on author's phone served 78% of viewers, and an ordinary author's phone left most viewers with the thumbnail. So the first phones to receive a photo post also fetch its `screen` size, whether or not anyone there looks.

- **Who.** A phone seed-fetches a post when the post is new to it, it came straight from its author (the sender is the author), and the phone would forward it (`SyncFeature.isForwardable`: an open circle above 64 participants that I take part in, not my own post, issued within 24 hours). In practice that is the up to 32 seeds, plus anyone who pulled it from the author within a day.
- **What.** The `screen` tier of every photo of the post, by the same rule as a post on screen (a photo without `screen` falls back to its thumbnail, which is already held). Never `full`.
- **How.** The ordinary fetch: the same candidates with the author as source, the same hash and size checks, the same 4 at once, the same busy waits. A seed fetch is not dropped when the post is off screen, and waits behind anything wanted for a post on screen or an opened photo. One that fails is retried by the existing rules (a candidate becomes reachable, the transport comes online, a tap).
- **Cost (call).** Up to 300,000 bytes per photo, 3,000,000 per post, on each seed. The bytes count against the 500 MB cache like any other photo of someone else's. `MediaLimits.seedFetch` (default true) turns it off.
- **Not covered.** A seed whose app is not running when the post arrives fetches nothing until it opens the app and sees the post, as before. Friends and private groups are unchanged.

### The author's side

The composer picks up to 10 photos from the photo library. Tiers are made on the phone before the post is signed, which takes well under a second per photo. The author's own tiers are stored as blobs, marked mine, and never evicted while the post exists. Nothing is uploaded anywhere.

The app closes its sockets when it goes to the background (`ReticaSocialApp.swift`), and a photo post can only be pulled from a phone that is running. So after a photo post is published, the app keeps the mesh running for up to 30 seconds in the background **(call)**, the way a push wake holds it for 20, so readers who are online or woken by the push can pull the post and its thumbnails before the author's phone goes quiet.

### Keeping and dropping

- My own posts' blobs are kept until I retract the post.
- Other people's blobs are a cache with a budget of 500 MB **(call)**. Over budget, the least recently shown go first, `full` before `screen` before `thumb`.
- A retract deletes the post's blob files here and stops serving them at once. A blob that a live post still refers to is kept. The retracted record itself stays in the store, hidden, as now; blob files are the first thing this app ever deletes.
- Blocking someone hides their photos with their posts, as records are hidden and not deleted. Their blobs are no longer served by this phone and are the first to go when the cache is over budget **(call)**. Unblocking shows what is still held and refetches the rest.

### Screens

- Composer: an "Add photos" button, a strip of the chosen photos with a remove button on each, and Post enabled with a photo and no text.
- Feed and profile: one photo at its own shape (capped in height); two to four in a grid; more than four shows four with "+N".
- Viewer: full screen, swipe between a post's photos, pinch to zoom, a progress ring while `full` arrives, Save to Photos.
- A photo whose every candidate failed keeps its placeholder and shows a small retry mark; tapping retries.

### Notifications

No change **(call)**. A photo post always arrives as a nudge, which carries no body, so its banner is the one a long text post gets today: "<Name> posted in <Group>". Saying "posted a photo" would need a new packet type, and the packet layout is frozen once shipped; it is not worth that now.

### Room for the original

Nothing is built, but three things keep the door open: tiers are a named list and unknown names are ignored, so a later `original` entry (with chunk hashes if it needs them) breaks no reader; blob fetch already takes a size ceiling and reports progress, as Nbhd's 25 MiB files do; and the storage row records the tier, so a later rule can treat originals differently.

## Testing

Follow `/Users/ell/development/ios/pods/ReTiCA/docs/testing-philosophy.md`: whole phones over `AppWorld` and `InMemoryFabric`, the scenario matrix written first, and the three-step mutation check on every test.

Scenarios a person can state:

- A photo I post shows on a friend's phone: placeholder with the post, then thumbnail, then screen size when on screen, then full size when opened.
- Scrolling past a photo fetches no `full` tier; a post never on screen fetches only its thumbnail (the cost guard).
- Someone not allowed to read a post cannot get its photos, from the author or from any other holder.
- A peer that sends other bytes, or more bytes than signed, is rejected and the next candidate is tried.
- The author goes offline after one friend has the photo; a second friend still gets it from the first.
- A retracted post's photos disappear here and are refused to others.
- The cache over budget drops the right tiers and never mine.
- A text-only post encodes byte for byte as before; an older reply without `blobs` still decodes.
- I post a photo and lock my phone; a friend who is online, and one woken by the push, both get the post and its thumbnail.
- A blocked person's photos are hidden and are not served by me; unblocking shows them again.
- In a group above the large threshold, the author never serves more than 4 transfers at once, and thumbnails arrive with the forwarded post without a separate fetch. Extend the spread simulation with `screen` fetches by viewers and record in `docs/testing/spread-limits.md` how long viewers wait and at what size the author's phone saturates.

The harness does not model real transfer time or a Resource failing part-way; say so, and check the live path on two devices before calling it working.

## Known limits accepted

- A reader who comes online after the author's 30 seconds, when nobody else holds the post yet, sees nothing of it until the author's app runs again or another holder is reachable. Long text posts already behave this way.
- A reader who has the post but not a tier sees the placeholder until a holder is reachable.
- ReticaSocial's mesh and its test fabric have no Resource or blob code yet; both are new work copied from Nbhd.
- A reader who saved or screenshotted a photo keeps it after a retract, as with any network.
- JPEG costs roughly twice the bytes of HEIC for the same quality.
- A relay or holder can see a public photo, and a member can see a circle's photo; there is no sealing.

## Left to the builder

- Exact JSON key spellings beyond those named, the blob table's columns, and the migration name.
- The JPEG quality ladder used to reach each cap.
- The grid's exact proportions and the height cap for a single photo.
- Backoff timings for a failed tier, within the pattern the pull retries already use.
- How the thumbnail fetches are batched when many posts arrive at once.
