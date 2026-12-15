import Foundation
import Testing
import ComposableArchitecture
import SocialKernel
@testable import SocialFeatures

/// The reaction and card-button scenarios (`docs/testing/reaction-scenarios.md`): whole phones
/// (`AppWorld`). A phone reacts through the open post (`reactionTapped`: the five, a chip and the
/// "+" picker all send it). A reaction no honest app would make is signed with the phone's own key
/// and handed to its sync layer, as another, modified, app would send it. The card's React button
/// is `postTapped` and its Comment button `commentTapped` (the views are not modelled).
@MainActor
@Suite(.serialized) struct ReactionScenarios {
    /// Strings another phone could send as a reaction that must never show: text, two emoji, a
    /// long string, a bare digit, and one character one byte over the limit.
    nonisolated static let invalid: [String] = [
        "lol",
        "👍👍",
        String(repeating: "ha", count: 150),
        "1",
        "👍" + String(repeating: "\u{0301}", count: 29) + "\u{20D0}",
    ]

    /// Emoji outside the five, one of each shape: plain, flag, skin tone, family, keycap.
    nonisolated static let others: [String] = ["🦄", "🇯🇵", "👍🏽", "👨‍👩‍👧", "1\u{FE0F}\u{20E3}"]

    /// Ada's Friends post, seen by her friends Bob and Cal.
    func friendsPost() async -> (world: AppWorld, ada: AppPhone, bob: AppPhone, cal: AppPhone, post: RecordID) {
        let world = AppWorld()
        let ada = await world.phone("Ada")
        let bob = await world.phone("Bob")
        let cal = await world.phone("Cal")
        await world.befriend(ada, bob)
        await world.befriend(ada, cal)
        let post = ada.post("New bike!")
        await world.settle()
        return (world, ada, bob, cal, post)
    }

    // MARK: - Review row 1: an invalid reaction is not shown and erases nothing

    @Test(arguments: invalid)
    func anInvalidReactionIsNotShownAndKeepsTheEarlierOne(_ string: String) async throws {
        let (world, ada, bob, cal, post) = await friendsPost()
        bob.react(on: post, "🎉")
        await world.settle()
        #expect(ada.feedItem(post)?.reactions == ["🎉": 1])

        let sent = try bob.sendRawReaction(string, on: post, in: .circle(FriendsCircle.id(of: ada.me)))
        await world.settle()
        // Held by both readers (so it is the fold that leaves it out), shown by none.
        #expect(await ada.stores(sent.id))
        #expect(await cal.stores(sent.id))
        for phone in [ada, bob, cal] {
            #expect(phone.feedItem(post)?.reactions == ["🎉": 1], "\(phone.name)")
        }
        #expect(bob.feedItem(post)?.myReaction == "🎉")
    }

    @Test(arguments: invalid)
    func anInvalidFirstReactionShowsNothing(_ string: String) async throws {
        let (world, ada, bob, cal, post) = await friendsPost()
        let sent = try bob.sendRawReaction(string, on: post, in: .circle(FriendsCircle.id(of: ada.me)))
        await world.settle()
        #expect(await ada.stores(sent.id))
        for phone in [ada, bob, cal] {
            #expect(phone.feedItem(post)?.reactions == [:], "\(phone.name)")
        }
        #expect(bob.feedItem(post)?.myReaction == nil)
    }

    // MARK: - Review row 3: an emoji outside the five is counted, and its chip joins it

    @Test(arguments: others)
    func anEmojiOutsideTheFiveIsCountedAndTappingItsChipJoins(_ emoji: String) async {
        let (world, ada, bob, cal, post) = await friendsPost()
        bob.react(on: post, emoji)
        await world.settle()
        for phone in [ada, bob, cal] {
            #expect(phone.feedItem(post)?.reactions == [emoji: 1], "\(phone.name)")
        }
        let reactions = ada.feedItem(post)?.reactions ?? [:]
        #expect(ReactionBody.bar(reactions) == ReactionBody.choices + [emoji])
        #expect(ReactionBody.summary(reactions).emoji == [emoji])
        #expect(ReactionBody.summary(reactions).total == 1)

        // Ada taps the chip: the same emoji, counted twice, and hers.
        ada.react(on: post, emoji)
        await world.settle()
        for phone in [ada, bob, cal] {
            #expect(phone.feedItem(post)?.reactions == [emoji: 2], "\(phone.name)")
        }
        #expect(ada.feedItem(post)?.myReaction == emoji)
        #expect(ReactionBody.summary(cal.feedItem(post)?.reactions ?? [:]).total == 2)

        // And again: hers is taken away, Bob's stays.
        ada.react(on: post, emoji)
        await world.settle()
        for phone in [ada, bob, cal] {
            #expect(phone.feedItem(post)?.reactions == [emoji: 1], "\(phone.name)")
        }
        #expect(ada.feedItem(post)?.myReaction == nil)
    }

    // MARK: - Review row 4: many different emoji, the card summary stays three and a total

    @Test func manyDifferentEmojiKeepTheSummaryToThreeAndATotal() async {
        let world = AppWorld()
        let ada = await world.phone("Ada")
        var friends: [AppPhone] = []
        for name in ["Bob", "Cal", "Dan", "Eve"] {
            let friend = await world.phone(name)
            await world.befriend(ada, friend)
            friends.append(friend)
        }
        let post = ada.post("Guess the cake")
        await world.settle()
        let everyone = [ada] + friends
        for (phone, emoji) in zip(everyone, ["🦄", "🎉", "👍", "🐙", "😢"]) {
            phone.react(on: post, emoji)
        }
        await world.settle()
        for phone in everyone {
            let summary = ReactionBody.summary(phone.feedItem(post)?.reactions ?? [:])
            #expect(summary.emoji == ["👍", "😢", "🎉"], "\(phone.name)")
            #expect(summary.total == 5, "\(phone.name)")
        }
        // Bob changes his to Ada's: still three emoji, still five reactions.
        friends[0].react(on: post, "🦄")
        await world.settle()
        for phone in everyone {
            let summary = ReactionBody.summary(phone.feedItem(post)?.reactions ?? [:])
            #expect(summary.emoji == ["🦄", "👍", "😢"], "\(phone.name)")
            #expect(summary.total == 5, "\(phone.name)")
        }
    }

    // MARK: - Review row 5: Comment focuses the field; React and the card do not

    enum Place: String, CaseIterable, Sendable, CustomTestStringConvertible {
        case feed, group
        var testDescription: String { rawValue }
    }

    /// Ada's post in `place`, seen by Bob (her friend; in `group`, also a member).
    func post(in place: Place) async -> (world: AppWorld, ada: AppPhone, bob: AppPhone, post: RecordID, group: CircleID?) {
        let world = AppWorld()
        let ada = await world.phone("Ada")
        let bob = await world.phone("Bob")
        switch place {
        case .feed:
            await world.befriend(ada, bob)
            let post = ada.post("Lunch on Saturday?")
            await world.settle()
            return (world, ada, bob, post, nil)
        case .group:
            let group = await world.group(owner: ada, members: [bob])
            let post = ada.postOnGroupPage(group, "Lunch on Saturday?")
            await world.settle()
            return (world, ada, bob, post, group)
        }
    }

    @Test(arguments: Place.allCases)
    func theCommentButtonOpensThePostWithTheFieldFocused(_ place: Place) async throws {
        let (world, ada, bob, post, group) = await self.post(in: place)
        bob.tapCardButton(.comment, on: post, in: group)
        let page = try #require(bob.openPostPage(in: group))
        #expect(page.item.id == post)
        #expect(page.focusComment)

        bob.typeAndSendOnOpenPage("I'm in", in: group)
        await world.settle()
        #expect(ada.feedItem(post)?.comments.map(\.text) == ["I'm in"])
        #expect(bob.feedItem(post)?.comments.map(\.text) == ["I'm in"])
    }

    @Test(arguments: Place.allCases)
    func theReactButtonAndTheCardOpenThePostWithoutFocus(_ place: Place) async throws {
        let (_, _, bob, post, group) = await self.post(in: place)
        for button in [CardButton.react, .card] {
            bob.closeOpenPostPage(in: group)
            #expect(bob.openPostPage(in: group) == nil)
            bob.tapCardButton(button, on: post, in: group)
            let page = try #require(bob.openPostPage(in: group), "\(button)")
            #expect(page.item.id == post, "\(button)")
            #expect(!page.focusComment, "\(button)")
        }
    }

    // MARK: - Block and retract, with an emoji outside the five

    @Test func aBlockedPersonsEmojiOutsideTheFiveIsHidden() async {
        let world = AppWorld()
        let ada = await world.phone("Ada")
        let bob = await world.phone("Bob")
        let cal = await world.phone("Cal")
        let group = await world.group(owner: cal, members: [ada, bob])
        let mine = ada.post("Ada's group post", to: .group(group))
        await world.settle()
        #expect(bob.sees(mine))
        ada.block(bob)
        await world.settle()
        bob.react(on: mine, "🦄")
        cal.react(on: mine, "🦊")
        await world.settle()
        #expect(ada.feedItem(mine)?.reactions == ["🦊": 1])
        #expect(cal.feedItem(mine)?.reactions == ["🦄": 1, "🦊": 1])   // the block is Ada's alone
    }

    @Test func retractingAnEmojiOutsideTheFiveBringsBackTheEarlierOne() async throws {
        let (world, ada, bob, cal, post) = await friendsPost()
        let scope = SocialKernel.Scope.circle(FriendsCircle.id(of: ada.me))
        bob.react(on: post, "🎉")
        await world.wait(seconds: 2)
        bob.react(on: post, "🦄")
        await world.settle()
        #expect(ada.feedItem(post)?.reactions == ["🦄": 1])
        let unicorn = try #require(await bob.newestRecord(.reaction, in: scope))
        #expect(unicorn.decode(ReactionBody.self)?.body.emoji == "🦄")

        let retract = RecordEnvelope(try bob.signer.sign(RetractBody(target: unicorn.id), kind: .retract,
                                                         scope: scope, issuedAt: bob.wallMillis + 1_000))
        bob.store.send(.sync(.publish(try #require(retract))))
        await world.settle()
        for phone in [ada, bob, cal] {
            #expect(phone.feedItem(post)?.reactions == ["🎉": 1], "\(phone.name)")
        }

        // Ada deletes the post: it leaves with its reactions.
        cal.react(on: post, "🦊")
        await world.settle()
        ada.delete(post)
        await world.settle()
        #expect(!bob.sees(post))
        #expect(!cal.sees(post))
    }
}

// MARK: - Driving the card buttons and the open post

enum CardButton: String, Sendable {
    /// The card's body.
    case card
    /// The card's React button: opens the page (`postTapped`, lane "screens").
    case react
    /// The card's Comment button: opens the page with the field focused.
    case comment
}

extension AppPhone {
    /// The wall clock, in the milliseconds records are stamped with.
    var wallMillis: UInt64 { UInt64(world.wallClock.value.timeIntervalSince1970 * 1000) }

    /// A reaction carrying `emoji` as is, signed with this phone's key, stamped a second after now
    /// and handed to its sync layer: what another app could send. Returns the record.
    @discardableResult
    func sendRawReaction(_ emoji: String, on post: RecordID, in scope: SocialKernel.Scope) throws -> RecordEnvelope {
        let envelope = try #require(RecordEnvelope(try signer.sign(
            ReactionBody(target: post, emoji: emoji), kind: .reaction, scope: scope, issuedAt: wallMillis + 1_000)))
        store.send(.sync(.publish(envelope)))
        return envelope
    }

    /// Tap a card's button in the feed, or on the group page when `group` is given.
    func tapCardButton(_ button: CardButton, on post: RecordID, in group: CircleID?) {
        if let group {
            openGroup(group)
            switch button {
            case .card, .react: store.send(.groups(.detail(.presented(.postTapped(post)))))
            case .comment: store.send(.groups(.detail(.presented(.commentTapped(post)))))
            }
        } else {
            switch button {
            case .card, .react: store.send(.feed(.postTapped(post)))
            case .comment: store.send(.feed(.commentTapped(post)))
            }
        }
    }

    /// The post page open over the feed, or over the group page when `group` is given.
    func openPostPage(in group: CircleID?) -> PostDetailFeature.State? {
        store.withState { group == nil ? $0.feed.detail : $0.groups.detail?.post }
    }

    func closeOpenPostPage(in group: CircleID?) {
        guard openPostPage(in: group) != nil else { return }
        if group == nil {
            store.send(.feed(.detail(.dismiss)))
        } else {
            store.send(.groups(.detail(.presented(.post(.dismiss)))))
        }
    }

    /// The open post page: type a comment and Send.
    func typeAndSendOnOpenPage(_ text: String, in group: CircleID?) {
        if group == nil {
            store.send(.feed(.detail(.presented(.binding(.set(\.commentDraft, text))))))
            store.send(.feed(.detail(.presented(.commentSubmitted))))
        } else {
            store.send(.groups(.detail(.presented(.post(.presented(.binding(.set(\.commentDraft, text))))))))
            store.send(.groups(.detail(.presented(.post(.presented(.commentSubmitted))))))
        }
    }
}
