# Hidden words design

Approved by the owner on 2026-12-16.

## Why

Apple expects an app with people's posts to offer a way to filter content. There is no central
authority to report anything to, so the app has blocking (built) and this: words I choose, hidden on
my phone.

## What a person gets

Me > Hidden words: add a word or phrase, see the list (newest first), remove one.

- Other people's posts and comments containing a listed word leave the feed, group pages and
  profiles. A hidden post takes its comments with it. My own posts and comments always show.
- An invitation to a group whose name contains a listed word is hidden, whether it is a public
  group's invitation or a private group someone added me to. A code I scanned myself still shows.
- No hidden text appears in a banner. Until Apple grants notification filtering, iOS shows
  "New activity" instead.
- The list stays on this phone and nobody is told. Nothing is deleted: removing a word brings
  everything back.

## Matching

Whole words or phrases, ignoring capitals, accents on Latin and Greek letters, and width. A word
boundary is needed only beside a letter or digit, so `C++`, `#tag` and emoji work. Chinese, Japanese,
Thai, Lao, Khmer and Burmese are written without spaces between words, so there a match anywhere
counts. Runs of spaces and line breaks count as one space; invisible characters are ignored.

## Approaches

1. **Remove from the screens (chosen).** The same as blocking, in the same places.
2. A "Hidden post, tap to show" placeholder. Rejected: it still tells you the post is there, and it
   is a weaker filter to show a reviewer.
3. A built-in word list. Rejected: it would need choosing for every language and would hide things
   nobody asked to hide. The list starts empty.

Neither Nbhd nor ReTiCAMsgr has a word filter to copy.

## Where it goes

- `SocialNotify/HiddenWords.swift`: the list and the matching. It is there because the notification
  extension needs it and may link nothing else.
- `FeedFold.hiding`: applied to the folded items by `FeedFeature` and `GroupDetailFeature`. Profiles
  are cut from the feed's items, so they follow.
- `GroupsFeature`: invitations and pending groups.
- `NotifySnapshot.hiddenWords` and `NotifyJudge`: banners. The field is optional, so a snapshot
  written by the previous version still loads.
- `HiddenWordsFeature`, `HiddenWordsView`: the screen. `HiddenWordsStore`: UserDefaults.

## Limits

- Words inside photos are not seen.
- A post too long for one packet arrives as a notice without its text, so its banner still says
  "Name posted".
- Names, profile text and the group cards on a profile are not filtered.
