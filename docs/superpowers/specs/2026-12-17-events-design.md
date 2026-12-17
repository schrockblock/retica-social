# Events: design

Date: 2026-12-17. Status: approved by the user 2026-12-17, with one change: the "no" answer reads "Can't go". Not built yet.

The user asked for events in the first release. They have not said what they picture people using
them for, so everything marked *my call* is a proposal.

## What it is for

Someone says "Potluck, Saturday 5 pm, Elm St garden" to their friends, a group, or everyone. People
tap "I'm going", and the host sees how many to expect. If the time changes, the people going are told.

**Goals:** post an event as easily as a post; see who is going; find what is coming up; hear about a
change or a cancellation.

**Not in this version:** "maybe", a limit on places, plus-ones, repeating events, co-hosts,
inviting particular people (make a group instead), maps, all-day events, reminders from this app
(the phone's calendar does that).

**It has failed if** someone turns up at the old time because the app knew about the change and did
not show it.

## Approaches

1. **An event is a post that also has a title, time and place (chosen, *my call*).** Photos, comments,
   reactions, audiences, delivery, large groups, deleting, hidden words and blocking already work for
   posts, so events get them. New: the details, "going", and changes.
2. **Copy Nbhd's announcements whole.** It is proven, but it is built around one community with
   official notices, and would need its own comments, photos and delivery here. We take its rules for
   going and for changes instead.
3. **A separate kind of record and its own tab.** Cleaner on paper, but every place that handles posts
   would need a second version, and a tab is a lot of room for something that is often empty.

## What people see

**Making one.** The box at the top of the feed, and on a group's page, gets an "Event" button beside
"Add photos". It opens a title, a start, an optional end and an optional place. The post's text becomes
the description and may be empty. The audience menu is unchanged.

**The card.** A normal post card with a block above the text:

    Sat 19 Dec, 5:00 PM – 8:00 PM
    Potluck
    Elm St garden
    12 going
    [ I'm going ]   [ Can't go ]

- Times are shown in the reader's own time zone.
- Two answers, "I'm going" and "Can't go" (the user's wording). The one I chose is highlighted; tapping
  it again takes it back, and tapping the other changes it.
- "12 going" opens the list of names: "Going", then "Can't go". The card counts only people going
  (*my call*). When nobody is going but someone can't, the line reads "1 can't go".
- The host is not counted unless they tap it too.
- Once the event is over, the buttons go and the card says "Ended". With no end time, it is over
  at the end of the day it started (*my call*).

**Coming up.** When at least one event I can see is still ahead, the top of the feed has a row, "Coming
up: Potluck, Saturday 5 PM", which opens a list of them all, soonest first. No row when there are none,
and no new tab (*my call*).

**On the event's page**, as well as comments and reactions:
- "Add to Calendar", which opens the phone's own new-event sheet, filled in. It needs no calendar
  permission. It is a copy: a later change does not update it, and the page says so if the time changed
  after I said I was going. iPhone and iPad only in this version.
- For the host: "Edit event" (title, time, place; not the description or photos) and "Cancel event".
  A cancelled event stays, marked "Cancelled", so people find out. "Delete post" still removes it
  without a word, so the confirmation suggests cancelling when someone is going.

**Notifications**
- A new event: as a new post, with its title and time: "Bob posted an event: Potluck, Sat 5:00 PM".
- A change or cancellation: only to people going: "Bob changed Potluck", "Bob cancelled Potluck".
- Someone going, or who can't go: none; the host sees the count (*my call*, to avoid a buzz per guest).

**Who can see my answer:** everyone who can see the event, by name. On a Public event that is anyone
with the host's ID, so there the first tap on either answer asks first and says so. Added while
building: a public group asks too ("Anyone can see your answer in <group name>."), since anyone can
read it; one yes on the device covers both.

## How it works

- `PostBody` gains an optional `event`: `title` (1 to 80 characters), `start`, `end?`, `place?` (1 to
  120). Left out of the JSON when absent, so ordinary posts sign exactly as before, as `media` does.
  `end` must be after `start`. With an event, the text may be empty. Added while building: no time
  after the year 9999, and an event lasts at most 31 days, so nobody can post one that never ends.
- New kind `rsvp`: `{post, answer}`, in the post's scope; `answer` is `going`, `cantGo` or `none` (taken
  back). The latest per person counts, as for reactions.
  It joins `Authorization.memberAnswerKinds`, so anyone who may comment may say they are going.
- New kind `eventEdit`: `{post, event, cancelled}`, replacing the details whole. It counts only from the
  post's own author (checked in `FeedFold`), and the latest wins. Cancelling is final.
- `FeedFold` fills `FeedItem.event`: current details, `cancelled`, who is going, who can't, my answer, and whether the time or
  place changed after my own "going".
- An invalid `event` is left out and the text still shows; with no text either, the post is dropped.
  This is the rule for photos today.
- `Interest` (who a large public group reaches first): an `rsvp` goes to the host; an `eventEdit` goes to
  everyone going.
- `NotifySnapshot` gains an optional list of the events I am going to, each with its host and title, so
  the notification can check who sent a change. Optional, so the version number stays.
- Hidden words also look in the title and place. Blocked people are left out of the names and count.
- The calendar sheet is `EKEventEditViewController`.

## Limits to accept

- The version on your phones now can't read an event and shows nothing, not even its text. Anyone
  testing needs the new version. This is why events belong before the first release.
- A change reaches a phone only when it can be reached. The app cannot promise everyone has seen it.
- A change too long for one packet arrives without a notification and shows when the app is opened.
- In a large public group the count can differ between phones for a while, as reactions do.

## Testing

Whole-phone scenarios first, from a written matrix (`docs/testing/event-scenarios.md`):
- each audience (Friends, private group, public group, large public group, Public) against: posted,
  going, can't go, answer changed, answer taken back, time changed, cancelled, deleted;
- each while the other phone is offline, then back, and after a restart;
- a change that arrives before its event, and two changes arriving out of order;
- both sides of "over": just before and just after the end, and with no end time;
- guards: nobody but the host can change or cancel; a blocked person is neither counted nor named; one
  "going" costs one delivery per person, as a reaction does.

Then the three-step check that each test can fail, and a look in the simulator.

## Order of work

1. The records and the fold. 2. Going, changes and delivery. 3. Notifications. 4. The box, card, page
and "Coming up". 5. Calendar, hidden words and blocking. 6. Simulator check, then both phones.
