import Foundation
import Testing
import ComposableArchitecture
import SocialKernel
import SocialStore
import SocialMeshTestSupport
@testable import SocialFeatures

/// The photo scenarios (`docs/testing/photo-scenarios.md`, where the matrix is): whole phones
/// (`AppWorld`) posting pictures through the composer, scrolling, opening, deleting, blocking and
/// locking, asserting what each person's photo tiles would draw (`shownTier`) and what crossed the
/// fabric (its blob counters).
///
/// The photo limits are the standard ones except `authorFirstUpTo`, shrunk from 64 to 4. A picture
/// is 200, 2,000 and 5,000 made-up bytes (thumb, screen, full) unless a row says otherwise.
///
/// The harness does not model (a pass says nothing about these): the time a blob takes and a
/// transfer failing part-way; the live runtime's limit on sends; `MeshHost`, iOS background time and
/// the push hub (`lockPhone()` is a copy of `MeshHost`'s logic, started by the real delegate); a push
/// waking a locked author; real JPEG encoding and decoding; the views; an unidentified requester.
@MainActor
@Suite(.serialized) struct PhotoScenarios {
    static func media() -> MediaLimits {
        var limits = MediaLimits.standard
        limits.authorFirstUpTo = 4
        return limits
    }

    static func world(media: MediaLimits = media(), limits: SpreadLimits = .standard) -> AppWorld {
        AppWorld(limits: limits, media: media)
    }

    static let picture = Picture(seed: 1)
    static let tiers = ["thumb", "screen", "full"]

    /// Waits (in real time; no virtual time passes) until the app has asked for the hold.
    static func holdAsked(_ phone: AppPhone) async -> Bool {
        await poll { await MainActor.run { phone.holdsAsked == 1 } }
    }

    // MARK: - The four stages

    @Test func aFriendSeesPlaceholderThenThumbThenScreenThenFull() async {
        let world = Self.world()
        let ada = await world.phone("Ada")
        let bob = await world.phone("Bob")
        await world.befriend(ada, bob)
        let picture = Self.picture

        let post = await ada.post(photos: [picture], text: "The allotment in June")
        await world.settle()
        // With the post itself: the photo's shape and its blur, before any bytes.
        let item = bob.feedItem(post)?.media.first
        #expect(item?.w == 400)
        #expect(item?.h == 300)
        #expect(item?.ph.isEmpty == false)
        // The thumbnail came in the same round trip: nothing was asked for on its own.
        #expect(await bob.shownTier(of: post) == "thumb")
        #expect(bob.blobAsks.isEmpty)

        bob.scrollTo(post)
        await world.settle()
        #expect(await bob.shownTier(of: post) == "screen")
        #expect(bob.blobAsks.map(\.blob) == [picture.hash("screen")])

        bob.open(of: post)
        await world.settle()
        #expect(await bob.shownTier(of: post) == "full")
        #expect(bob.blobAsks.map(\.blob) == [picture.hash("screen"), picture.hash("full")])
        #expect(world.fabric.blobBytes(to: bob.me) == 7_000)
        bob.closeViewer()
        #expect(await bob.shownTier(of: post) == "screen", "back in the feed the card draws the screen size")

        // Ada sees her own photo at every size without asking anyone.
        #expect(await ada.shownTier(of: post) == "screen")
        ada.open(of: post)
        await world.settle()
        #expect(await ada.shownTier(of: post) == "full")
        #expect(ada.blobAsks.isEmpty)
    }

    // MARK: - Scrolling past (the cost guard)

    struct Scrolled {
        var world: AppWorld
        var ada: AppPhone
        var bob: AppPhone
        /// Newest first, as the feed shows them.
        var posts: [RecordID]
        var pictures: [Picture]
        /// Pulls Bob had made before the first photo post (becoming friends).
        var pullsBefore: Int
    }

    /// Ada posts four photo posts; Bob's feed stops with the newest on screen. He never opens one.
    static func scrolled() async -> Scrolled {
        let world = Self.world()
        let ada = await world.phone("Ada")
        let bob = await world.phone("Bob")
        await world.befriend(ada, bob)
        let pullsBefore = world.fabric.pulls(by: bob.me)
        var posts: [RecordID] = []
        var pictures: [Picture] = []
        for seed in 1...4 {
            let picture = Picture(seed: UInt8(seed))
            posts.insert(await ada.post(photos: [picture], text: "Photo \(seed)"), at: 0)
            pictures.insert(picture, at: 0)
            await world.settle()
            await world.wait(seconds: 1)
        }
        bob.scrollTo(posts[0])
        await world.settle()
        return Scrolled(world: world, ada: ada, bob: bob, posts: posts, pictures: pictures, pullsBefore: pullsBefore)
    }

    @Test func scrollingPastNeverFetchesFull() async {
        let run = await Self.scrolled()
        #expect(run.bob.feedTexts == ["Photo 4", "Photo 3", "Photo 2", "Photo 1"])
        // On screen, and the next two below it: screen size. The one beyond: its thumbnail.
        for index in 0...2 {
            #expect(await run.bob.shownTier(of: run.posts[index]) == "screen", "post \(index)")
        }
        #expect(await run.bob.shownTier(of: run.posts[3]) == "thumb")
        let fulls = Set(run.pictures.map { $0.hash("full") })
        #expect(run.bob.blobAsks.allSatisfy { !fulls.contains($0.blob) }, "no full size was asked for")
        for picture in run.pictures {
            #expect(!(await run.bob.holds(picture.hash("full"))))
        }
    }

    @Test func aPostNeverOnScreenCostsOnlyItsThumbnail() async {
        let run = await Self.scrolled()
        // Three screen sizes (2,000 bytes each) and nothing else crossed as a blob.
        #expect(run.world.fabric.blobBytes(to: run.bob.me) == 6_000)
        #expect(run.bob.blobAsks.count == 3)
        // The post never on screen: no blob request at all; its thumbnail came with the post.
        let never = run.pictures[3]
        let its = Set(Self.tiers.map { never.hash($0) })
        #expect(run.bob.blobAsks.allSatisfy { !its.contains($0.blob) })
        #expect(await run.bob.holds(never.hash("thumb")))
        #expect(!(await run.bob.holds(never.hash("screen"))))
        // Four posts cost at most four pulls.
        #expect(run.world.fabric.pulls(by: run.bob.me) - run.pullsBefore <= 4)
    }

    // MARK: - Who may have it

    @Test func aStrangerGetsNothingFromTheAuthorOrFromAnotherHolder() async {
        let world = Self.world()
        let ada = await world.phone("Ada")
        let bob = await world.phone("Bob")
        let cal = await world.phone("Cal")
        let eve = await world.phone("Eve")
        let group = await world.group(owner: ada, members: [bob, cal])
        let picture = Self.picture
        let post = await ada.post(photos: [picture], text: "For the street only", to: .group(group))
        await world.settle()
        bob.scrollTo(post)
        await world.settle()
        #expect(await bob.shownTier(of: post) == "screen")

        // Eve is not in the group: the author and the other holder both refuse, for every tier.
        #expect(!eve.sees(post))
        for holder in [ada, bob] {
            for tier in ["thumb", "screen"] {
                #expect(await eve.ask(holder, for: picture.hash(tier), of: post) == .refused, "\(holder.name) \(tier)")
            }
        }
        // ...which is what a member hears for a tier the holder does not have: nothing is revealed.
        #expect(!(await bob.holds(picture.hash("full"))))
        #expect(await cal.ask(bob, for: picture.hash("full"), of: post) == .refused)
        #expect(world.fabric.blobBytes(to: eve.me) == 0)

        // A member is given it, by either.
        #expect(await cal.ask(bob, for: picture.hash("screen"), of: post) == .bytes(picture.photo.data("screen")))
        #expect(await cal.ask(ada, for: picture.hash("screen"), of: post) == .bytes(picture.photo.data("screen")))

        // Removed from the group, Cal is a stranger to it.
        ada.removeFromGroup(group, cal)
        await world.settle()
        for holder in [ada, bob] {
            #expect(await cal.ask(holder, for: picture.hash("screen"), of: post) == .refused, "\(holder.name), after removal")
        }
    }

    @Test func aPublicPhotoIsSeenByAStrangerWhoOpensTheProfile() async {
        let world = Self.world()
        let ada = await world.phone("Ada")
        let eve = await world.phone("Eve")
        let picture = Self.picture
        let post = await ada.post(photos: [picture], text: "Open day", to: .everyone)
        await world.settle()
        #expect(!eve.sees(post))

        eve.openProfile(ada)
        await world.settle()
        #expect(eve.presentedProfile?.timeline.map(\.id) == [post])
        #expect(await eve.shownTier(of: post) == "thumb")
        #expect(eve.blobAsks.isEmpty)
        eve.store.send(.profile(.presented(.postsVisible([post]))))
        await world.settle()
        #expect(await eve.shownTier(of: post) == "screen")
        eve.store.send(.profile(.presented(.photoTapped(post, index: 0))))
        await world.settle()
        #expect(await eve.shownTier(of: post) == "full")
    }

    /// The other screens that show photos fetch as the feed does: a group's page and a post's page.
    @Test func theGroupPageAndThePostPageFetchAsTheFeedDoes() async {
        let s = await Self.three()
        let picture = Self.picture
        // Bob, on the group's page.
        s.bob.openGroup(s.group)
        #expect(await s.bob.shownTier(of: s.post) == "thumb")
        s.bob.store.send(.groupPostsVisible([s.post]))
        await s.world.settle()
        #expect(await s.bob.shownTier(of: s.post) == "screen")
        s.bob.store.send(.photoTapped(s.post, index: 0))
        await s.world.settle()
        #expect(s.bob.store.withState { $0.viewer?.post } == s.post)
        #expect(await s.bob.shownTier(of: s.post) == "full")
        #expect(s.bob.blobAsks.map(\.blob) == [picture.hash("screen"), picture.hash("full")])

        // Cal, on the post's own page (opened from the feed).
        s.cal.openPost(s.post)
        s.cal.store.send(.feed(.detail(.presented(.postsVisible([s.post])))))
        await s.world.settle()
        #expect(await s.cal.shownTier(of: s.post) == "screen")
        s.cal.store.send(.feed(.detail(.presented(.photoTapped(s.post, index: 0)))))
        await s.world.settle()
        #expect(await s.cal.shownTier(of: s.post) == "full")
        #expect(s.cal.blobAsks.map(\.blob) == [picture.hash("screen"), picture.hash("full")])
    }

    /// Bob sleeps through six posts of ten photos whose thumbnails are as large as a thumbnail may
    /// be (20,000 bytes): more than one reply can carry (the 1,000,000-byte cap). The posts all
    /// come; the thumbnails that did not fit are fetched one by one; each is moved once.
    @Test func afterALongSleepEveryThumbnailStillArrives() async {
        let world = Self.world()
        let ada = await world.phone("Ada")
        let bob = await world.phone("Bob")
        await world.befriend(ada, bob)
        bob.sleep()
        var posts: [RecordID] = []
        var thumbs: Set<BlobID> = []
        for post in 0..<6 {
            let pictures = (0..<10).map { Picture(seed: UInt8(post * 10 + $0), thumb: 20_000) }
            thumbs.formUnion(pictures.map { $0.hash("thumb") })
            posts.append(await ada.post(photos: pictures, text: "Day \(post + 1)"))
            await world.settle()
            await world.wait(seconds: 1)
        }

        bob.wake()
        await world.settle()
        for post in posts {
            #expect(bob.sees(post))
            for photo in 0..<10 {
                #expect(await bob.shownTier(of: post, photo: photo) == "thumb", "photo \(photo)")
            }
        }
        // Some came with the posts, the rest as blobs: each thumbnail asked for at most once, and
        // nothing but thumbnails.
        let asked = bob.blobAsks.map(\.blob)
        #expect(!asked.isEmpty, "sixty thumbnails do not fit one reply")
        #expect(asked.count < 60, "some did")
        #expect(Set(asked).count == asked.count, "none twice")
        #expect(Set(asked).isSubset(of: thumbs))
        #expect(world.fabric.blobBytes(to: bob.me) == asked.count * 20_000)
    }

    // MARK: - A holder that sends something else

    struct Three {
        var world: AppWorld
        var ada: AppPhone
        var bob: AppPhone
        var cal: AppPhone
        var group: CircleID
        var post: RecordID
    }

    /// Ada's group with Bob and Cal; Ada posts `picture` there; everyone has the post and thumbnail.
    static func three(_ picture: Picture = picture, media: MediaLimits = media()) async -> Three {
        let world = Self.world(media: media)
        let ada = await world.phone("Ada")
        let bob = await world.phone("Bob")
        let cal = await world.phone("Cal")
        let group = await world.group(owner: ada, members: [bob, cal])
        let post = await ada.post(photos: [picture], text: "Bins go out on Tuesday", to: .group(group))
        await world.settle()
        return Three(world: world, ada: ada, bob: bob, cal: cal, group: group, post: post)
    }

    @Test func corruptBytesFromOneHolderAreRejectedAndTheNextServes() async {
        let s = await Self.three()
        let picture = Self.picture
        // Cal has looked at it properly, so she holds every size.
        s.cal.scrollTo(s.post)
        s.cal.open(of: s.post)
        await s.world.settle()
        #expect(await s.cal.shownTier(of: s.post) == "full")

        // Ada's phone now sends other bytes under the photo's name.
        s.world.fabric.corruptBlobs(from: s.ada.me)
        s.bob.scrollTo(s.post)
        await s.world.settle()
        #expect(await s.bob.shownTier(of: s.post) == "screen", "the real photo, from Cal")
        #expect(s.world.fabric.blobServersAsked(by: s.bob.me, for: picture.hash("screen")) == [s.ada.me, s.cal.me])
        #expect(await s.bob.blobStore.held() == [picture.hash("thumb"), picture.hash("screen")],
                "nothing of the wrong bytes was kept")

        // Every holder sends wrong bytes: nothing larger is shown, and the mark offers a retry.
        s.world.fabric.corruptBlobs(from: s.cal.me)
        s.bob.open(of: s.post)
        await s.world.settle()
        #expect(await s.bob.shownTier(of: s.post) == "screen")
        #expect(s.bob.hasRetryMark(of: s.post))
        #expect(await s.bob.blobStore.held() == [picture.hash("thumb"), picture.hash("screen")])
        #expect(s.world.fabric.blobServersAsked(by: s.bob.me, for: picture.hash("full")) == [s.ada.me, s.cal.me])

        // Cal's phone is honest again; a tap on the mark gets it.
        s.world.fabric.corruptBlobs(from: s.cal.me, false)
        s.bob.tapRetry(of: s.post)
        await s.world.settle()
        #expect(await s.bob.shownTier(of: s.post) == "full")
        #expect(!s.bob.hasRetryMark(of: s.post))
    }

    @Test func oversizeBytesAreRejected() async {
        let s = await Self.three()
        let picture = Self.picture
        s.cal.scrollTo(s.post)
        await s.world.settle()

        s.world.fabric.oversizeBlobs(from: s.ada.me)
        s.bob.scrollTo(s.post)
        await s.world.settle()
        #expect(await s.bob.shownTier(of: s.post) == "screen")
        #expect(s.world.fabric.blobServersAsked(by: s.bob.me, for: picture.hash("screen")) == [s.ada.me, s.cal.me])
        #expect(s.world.fabric.blobBytes(to: s.bob.me, from: s.ada.me) == 0, "the offer was refused before any bytes")
        #expect(s.world.fabric.blobBytes(to: s.bob.me) == 2_000)
    }

    // MARK: - The author is gone

    enum Audience: String, CaseIterable, Sendable, CustomTestStringConvertible {
        case friends, group
        var testDescription: String { rawValue }
    }

    @Test(arguments: Audience.allCases)
    func theAuthorGoesOfflineAndASecondFriendGetsThePhotoFromTheFirst(_ audience: Audience) async {
        let world = Self.world()
        let ada = await world.phone("Ada")
        let bob = await world.phone("Bob")
        let cal = await world.phone("Cal")
        var to = AppPhone.Audience.friends
        switch audience {
        case .friends:
            await world.befriend(ada, bob)
            await world.befriend(ada, cal)
        case .group:
            to = .group(await world.group(owner: ada, members: [bob, cal]))
        }
        let picture = Self.picture
        cal.sleep()
        let post = await ada.post(photos: [picture], text: "Back from the coast", to: to)
        await world.settle()
        bob.scrollTo(post)
        await world.settle()
        #expect(await bob.shownTier(of: post) == "screen")

        ada.goOffline()
        cal.wake()
        await world.settle()
        #expect(cal.sees(post), "the post, from Bob")
        #expect(await cal.shownTier(of: post) == "thumb", "and its thumbnail with it")
        #expect(cal.blobAsks.isEmpty)
        cal.scrollTo(post)
        await world.settle()
        #expect(await cal.shownTier(of: post) == "screen")
        #expect(world.fabric.blobTransfers(from: bob.me, to: cal.me) == 1)
        #expect(world.fabric.blobTransfers(from: ada.me, to: cal.me) == 0)

        // Bob never opened it, so nobody reachable holds the full size: Cal keeps the screen size.
        cal.open(of: post)
        await world.settle()
        #expect(await cal.shownTier(of: post) == "screen")
        #expect(cal.hasRetryMark(of: post))
        ada.comeOnline()
        await world.settle()
        #expect(await cal.shownTier(of: post) == "full", "asked again when Ada is reachable")
    }

    enum Recovery: String, CaseIterable, Sendable, CustomTestStringConvertible {
        /// The only holder was away and comes back.
        case holderReturns
        /// The only holder sent wrong bytes, then is honest: nothing happens until the mark is tapped.
        case tap
        var testDescription: String { rawValue }
    }

    /// The spec's known limit, one tier up: with no holder reachable the tier below stays, with a
    /// retry mark, until a holder is.
    @Test(arguments: Recovery.allCases)
    func aTierNobodyReachableHoldsShowsTheOneBelowWithARetryMark(_ recovery: Recovery) async {
        let world = Self.world()
        let ada = await world.phone("Ada")
        let bob = await world.phone("Bob")
        await world.befriend(ada, bob)
        let post = await ada.post(photos: [Self.picture], text: "Frost on the beans")
        await world.settle()

        switch recovery {
        case .holderReturns: ada.goOffline()
        case .tap: world.fabric.corruptBlobs(from: ada.me)
        }
        bob.scrollTo(post)
        await world.settle()
        #expect(await bob.shownTier(of: post) == "thumb")
        #expect(bob.hasRetryMark(of: post))

        switch recovery {
        case .holderReturns:
            ada.comeOnline()
            await world.settle()
        case .tap:
            world.fabric.corruptBlobs(from: ada.me, false)
            await world.settle()
            #expect(await bob.shownTier(of: post) == "thumb", "nothing asks again by itself")
            bob.tapRetry(of: post)
            await world.settle()
        }
        #expect(await bob.shownTier(of: post) == "screen")
        #expect(!bob.hasRetryMark(of: post))
    }

    /// The spec's known limit: a reader who has the post but no tier sees the blur until a holder is
    /// reachable. Cal's phone keeps nothing of other people's photos (a cache budget of 0), so the
    /// post Bob gets from her comes with no thumbnail.
    @Test func aReaderWithThePostButNoTierSeesThePlaceholderUntilAHolderIsReachable() async {
        var nothing = Self.media()
        nothing.cacheBudgetBytes = 0
        let world = Self.world()
        let ada = await world.phone("Ada")
        let bob = await world.phone("Bob")
        let cal = await world.phone("Cal", media: nothing)
        let group = await world.group(owner: ada, members: [bob, cal])
        bob.sleep()
        let post = await ada.post(photos: [Self.picture], text: "Skip arrives Friday", to: .group(group))
        await world.settle()
        #expect(await cal.shownTier(of: post) == "placeholder")

        ada.goOffline()
        bob.wake()
        await world.settle()
        #expect(bob.sees(post))
        #expect(await bob.shownTier(of: post) == "placeholder")
        #expect(bob.hasRetryMark(of: post))

        ada.comeOnline()
        await world.settle()
        #expect(await bob.shownTier(of: post) == "thumb")
        #expect(!bob.hasRetryMark(of: post))
    }

    // MARK: - Locking the phone

    /// Review Focus 3. Ada posts a photo and locks her phone a second later. Bob is online; Cal's
    /// phone is asleep and is woken `wakeAt` seconds after the post, inside the 30-second hold.
    @Test(arguments: [10, 25])
    func iPostAndLockMyPhoneAndAnOnlineFriendAndAPushWokenFriendBothGetIt(wakeAt: Int) async {
        let world = Self.world()
        let ada = await world.phone("Ada")
        let bob = await world.phone("Bob")
        let cal = await world.phone("Cal")
        await world.befriend(ada, bob)
        await world.befriend(ada, cal)
        cal.sleep()

        let post = await ada.post(photos: [Self.picture], text: "Sunset from the hill")
        #expect(await Self.holdAsked(ada), "publishing a photo post asks for the hold")
        await world.advance(seconds: 1)
        ada.lockPhone()
        #expect(await ada.isOnAir, "locked, and still on the air")

        await world.advance(seconds: wakeAt - 1)
        cal.wake()
        await world.advance(seconds: 3)
        #expect(await ada.isOnAir)
        for phone in [bob, cal] {
            #expect(phone.sees(post), "\(phone.name)")
            #expect(await phone.shownTier(of: post) == "thumb", "\(phone.name)")
            #expect(phone.blobAsks.isEmpty, "\(phone.name): the thumbnail came with the post")
        }

        // The radio itself: on the air half a second before the 30 seconds are up, off at 30.
        await world.advance(seconds: 29 - (wakeAt + 3))
        await world.tick()
        #expect(await ada.isOnAir, "at 29.5 s")
        await world.tick()
        #expect(!(await ada.isOnAir), "at 30 s")
        #expect(ada.holdsAsked == 1)
    }

    /// The accepted limit, asserted as it is: a reader who wakes after the hold, when nobody else
    /// holds the post, sees nothing of it until the author's app runs again.
    @Test func afterTheHoldALateReaderSeesNothingUntilIReturn() async {
        let world = Self.world()
        let ada = await world.phone("Ada")
        let cal = await world.phone("Cal")
        await world.befriend(ada, cal)
        cal.sleep()

        let post = await ada.post(photos: [Self.picture], text: "Sunset from the hill")
        #expect(await Self.holdAsked(ada))
        await world.advance(seconds: 1)
        ada.lockPhone()
        await world.advance(seconds: 34)
        #expect(!(await ada.isOnAir), "35 s after the post the hold is over")

        cal.wake()
        await world.settle()
        #expect(!cal.sees(post), "the nudge arrived; the post cannot be pulled from a phone that is off")
        #expect(await cal.shownTier(of: post) == nil)

        ada.unlockPhone()
        await world.settle()
        #expect(cal.sees(post))
        #expect(await cal.shownTier(of: post) == "thumb")
    }

    /// Ada has no connection when she posts; a minute later she has one and the post goes out; she
    /// locks her phone a second after that. Cal's phone is woken 5 seconds after the post went
    /// out, and nobody else holds it. The hold is meant for exactly this reader. (With a third
    /// friend online when it went out, Cal gets it from them: row 8.)
    @Test func aPhotoPostedWithNoConnectionIsStillHeldForWhenItGoesOut() async {
        let world = Self.world()
        let ada = await world.phone("Ada")
        let cal = await world.phone("Cal")
        await world.befriend(ada, cal)
        cal.sleep()
        ada.goOffline()

        let post = await ada.post(photos: [Self.picture], text: "From the tunnel")
        #expect(await Self.holdAsked(ada))
        await world.advance(seconds: 60)
        ada.comeOnline()
        await world.advance(seconds: 1)
        ada.lockPhone()
        await world.advance(seconds: 4)
        cal.wake()
        await world.settle()
        withKnownIssue("The 30-second hold starts when the post is published (MediaFeature.want sends holdForPhotoPost on postStored; ReticaSocial/AppRuntime.swift MeshHost.holdAfterPhotoPost sleeps from then), not when it first goes out. A photo posted with no connection has used up its hold by the time the connection returns, so locking the phone then takes it off the air at once and a reader woken by the push cannot pull the post. Read from the source, not run on a device.") {
            #expect(cal.sees(post), "woken 5 s after the post went out")
        }
        ada.unlockPhone()
        await world.settle()
        #expect(cal.sees(post))
        #expect(await cal.shownTier(of: post) == "thumb")
    }

    // MARK: - Taking a post back

    @Test func aRetractedPostsPhotosDisappearAndAreRefused() async {
        let s = await Self.three()
        let picture = Self.picture
        s.bob.scrollTo(s.post)
        await s.world.settle()
        #expect(await s.bob.shownTier(of: s.post) == "screen")
        #expect(await s.cal.shownTier(of: s.post) == "thumb")
        // Bob has the photo open when it is taken back.
        s.bob.open(of: s.post)
        await s.world.settle()
        #expect(await s.bob.shownTier(of: s.post) == "full")
        #expect(s.bob.store.withState { $0.viewer?.post } == s.post)

        s.ada.delete(s.post)
        await s.world.settle()
        #expect(s.bob.store.withState { $0.viewer } == nil, "the viewer closes")
        for phone in [s.ada, s.bob, s.cal] {
            #expect(!phone.sees(s.post), "\(phone.name)")
            #expect(await phone.shownTier(of: s.post) == nil, "\(phone.name)")
            #expect(await phone.blobStore.held().isEmpty, "\(phone.name)'s files are deleted, the author's own included")
        }
        // Whoever still asks is refused, by the author and by the reader who had it.
        #expect(await s.cal.ask(s.ada, for: picture.hash("screen"), of: s.post) == .refused)
        #expect(await s.cal.ask(s.bob, for: picture.hash("thumb"), of: s.post) == .refused)
    }

    /// Lane gap: a retract that arrives before its post is not routed to media. Bob sleeps through
    /// the post and its retract; on waking the retract (one packet) is in before the post is pulled.
    @Test func aRetractThatArrivesBeforeItsPostLeavesNoPhotosBehind() async {
        let world = Self.world()
        let ada = await world.phone("Ada")
        let bob = await world.phone("Bob")
        await world.befriend(ada, bob)
        bob.sleep()
        let post = await ada.post(photos: [Self.picture], text: "Wrong photo")
        await world.settle()
        ada.delete(post)
        await world.settle()

        bob.wake()
        await world.settle()
        #expect(!bob.sees(post))
        #expect(await bob.shownTier(of: post) == nil)
        #expect(await bob.blobStore.held().isEmpty, "no photo of a post already taken back is kept")
        #expect(bob.blobAsks.isEmpty, "and none is asked for")
    }

    /// Review Focus 5: two posts name the same photo and one is taken back.
    @Test func twoPostsShareAPhotoAndRetractingOneKeepsItForTheOther() async {
        let s = await Self.three()
        let picture = Self.picture
        let first = s.post
        s.bob.scrollTo(first)
        await s.world.settle()
        await s.world.wait(seconds: 1)
        let second = await s.ada.post(photos: [picture], text: "Bins again, same photo", to: .group(s.group))
        await s.world.settle()
        s.bob.scrollTo(second, first)
        await s.world.settle()
        #expect(await s.bob.shownTier(of: second) == "screen")
        let asks = s.bob.blobAsks.count
        #expect(asks == 1, "the same bytes are fetched once")

        s.ada.delete(first)
        await s.world.settle()
        #expect(!s.bob.sees(first))
        #expect(await s.bob.shownTier(of: second) == "screen", "the live post keeps its photo")
        #expect(s.bob.blobAsks.count == asks, "without fetching it again")
        #expect(await s.ada.shownTier(of: second) == "screen", "and so does the author")
        for tier in Self.tiers { #expect(await s.ada.holds(picture.hash(tier)), "\(tier)") }

        // Bob serves it for the live post only.
        #expect(await s.cal.ask(s.bob, for: picture.hash("screen"), of: first) == .refused)
        #expect(await s.cal.ask(s.bob, for: picture.hash("screen"), of: second) == .bytes(picture.photo.data("screen")))
        s.ada.goOffline()
        s.cal.scrollTo(second)
        await s.world.settle()
        #expect(await s.cal.shownTier(of: second) == "screen")
    }

    // MARK: - Blocking

    /// Lane gap: media has no unblock action. Bob blocks Ada and unblocks her.
    @Test func aBlockedPersonsPhotosAreHiddenAndNotServedAndReturnOnUnblock() async {
        let s = await Self.three()
        let picture = Self.picture
        s.bob.scrollTo(s.post)
        await s.world.settle()
        #expect(await s.bob.shownTier(of: s.post) == "screen")
        // Ada is away, so Bob is the only phone Cal could get the screen size from.
        s.ada.goOffline()

        s.bob.block(s.ada)
        await s.world.settle()
        #expect(!s.bob.sees(s.post))
        #expect(await s.bob.shownTier(of: s.post) == nil)
        #expect(await s.bob.holds(picture.hash("screen")), "hidden, not deleted")

        s.cal.scrollTo(s.post)
        await s.world.settle()
        #expect(await s.cal.shownTier(of: s.post) == "thumb")
        #expect(s.cal.hasRetryMark(of: s.post))
        #expect(s.world.fabric.blobServersAsked(by: s.cal.me, for: picture.hash("screen")) == [s.bob.me])
        #expect(s.world.fabric.blobTransfers(from: s.bob.me, to: s.cal.me) == 0, "Bob does not serve a blocked person's photo")

        let asks = s.bob.blobAsks.count
        s.bob.unblock(s.ada)
        await s.world.settle()
        #expect(s.bob.sees(s.post))
        #expect(await s.bob.shownTier(of: s.post) == "screen", "what is still held shows again")
        #expect(s.bob.blobAsks.count == asks)
        s.cal.tapRetry(of: s.post)
        await s.world.settle()
        #expect(await s.cal.shownTier(of: s.post) == "screen", "and is served again")
        #expect(s.world.fabric.blobTransfers(from: s.bob.me, to: s.cal.me) == 1)

        // The rest is fetched again: the full size, from Ada once she is back.
        s.ada.comeOnline()
        await s.world.settle()
        s.bob.open(of: s.post)
        await s.world.settle()
        #expect(await s.bob.shownTier(of: s.post) == "full")
    }

    // MARK: - The cache

    /// Bob's cache holds exactly one whole photo of someone else's and one more thumbnail
    /// (7,400 bytes). `overBy`: 0, the second post's thumbnail brings it exactly to the budget;
    /// 1, one byte over.
    @Test(arguments: [0, 1])
    func theCacheOverBudgetDropsFullFirstAndNeverMine(overBy: Int) async {
        let own = Picture(seed: 9)
        let one = Picture(seed: 1)
        let two = Picture(seed: 2, thumb: 200 + overBy)
        var small = Self.media()
        small.cacheBudgetBytes = one.totalBytes + 200
        let world = Self.world()
        let ada = await world.phone("Ada")
        let bob = await world.phone("Bob", media: small)
        await world.befriend(ada, bob)

        let mine = await bob.post(photos: [own], text: "My own")
        await world.settle()
        let first = await ada.post(photos: [one], text: "One")
        await world.settle()
        bob.scrollTo(first)
        bob.open(of: first)
        await world.settle()
        bob.closeViewer()
        for tier in Self.tiers { #expect(await bob.holds(one.hash(tier)), "\(tier)") }

        await world.wait(seconds: 1)
        let second = await ada.post(photos: [two], text: "Two")
        await world.settle()
        #expect(await bob.holds(two.hash("thumb")))
        // Exactly at the budget nothing goes; one byte over, the full size goes and nothing else.
        #expect(await bob.holds(one.hash("full")) == (overBy == 0))
        #expect(await bob.holds(one.hash("screen")))
        #expect(await bob.holds(one.hash("thumb")))

        // 2,000 more bytes: over the budget either way unless the full size already went.
        bob.scrollTo(second)
        await world.settle()
        #expect(!(await bob.holds(one.hash("full"))), "the full size goes first")
        #expect(await bob.shownTier(of: first) == "screen")
        #expect(await bob.shownTier(of: second) == "screen")
        #expect(await bob.holds(one.hash("thumb")))
        // Mine are never dropped and never counted, though they alone are 7,200 bytes.
        for tier in Self.tiers { #expect(await bob.holds(own.hash(tier)), "my own \(tier)") }
        #expect(await bob.shownTier(of: mine) == "screen")
    }

    // MARK: - Relaunch

    @Test func photosSurviveARelaunchWithoutRefetching() async {
        let world = Self.world()
        let ada = await world.phone("Ada")
        let bob = await world.phone("Bob")
        let cal = await world.phone("Cal")
        await world.befriend(ada, bob)
        await world.befriend(ada, cal)
        let post = await ada.post(photos: [Self.picture], text: "The new shed")
        await world.settle()
        bob.scrollTo(post)
        bob.open(of: post)
        await world.settle()
        bob.closeViewer()
        let asks = bob.blobAsks.count
        #expect(asks == 2)

        await bob.relaunch()
        await world.settle()
        #expect(await bob.shownTier(of: post) == "screen")
        bob.scrollTo(post)
        bob.open(of: post)
        await world.settle()
        #expect(await bob.shownTier(of: post) == "full")
        #expect(bob.blobAsks.count == asks, "nothing is fetched twice")

        // The author quits and reopens: her photo is still hers to serve.
        await ada.relaunch()
        await world.settle()
        cal.scrollTo(post)
        await world.settle()
        #expect(await cal.shownTier(of: post) == "screen")
        #expect(world.fabric.blobTransfers(from: ada.me, to: cal.me) == 1)
        #expect(await ada.shownTier(of: post) == "screen")
    }

    // MARK: - Large groups

    /// A public group at and above the spread threshold (shrunk to 4 participants): above it the
    /// author sends the post to 2 seeds and the rest get it forwarded or by reconciling. Either way
    /// every thumbnail arrives with the post: no blob request is made by anyone.
    @Test(arguments: [4, 5])
    func thumbsArriveWithTheForwardedPost(participants: Int) async {
        let world = Self.world(limits: shrunkSpreadLimits())
        let ada = await world.phone("Ada")
        var others: [AppPhone] = []
        for index in 0..<(participants - 1) { others.append(await world.phone("Member \(index)")) }
        let group = await PublicGroupScenarios.publicGroup(in: world, owner: ada, joiners: others)
        await world.advance(minutes: 6)
        #expect(ada.syncParticipants(group).count == participants)

        let post = await ada.post(photos: [Self.picture], text: "First courgettes", to: .group(group))
        await world.settle()
        await world.advance(minutes: 5)
        #expect(world.fabric.sent(of: post, from: ada.me) == (participants > 4 ? 2 : participants - 1))
        for phone in others {
            #expect(phone.sees(post), "\(phone.name)")
            #expect(await phone.shownTier(of: post) == "thumb", "\(phone.name)")
        }
        #expect(world.fabric.blobRequests.isEmpty, "no thumbnail was fetched on its own")
    }

    /// `authorFirstUpTo`, shrunk to 4: Bob gets the post from another member while Ada is away.
    /// With 4 readers he asks Ada first once she is back; with 5 he asks the phone the post came
    /// from, then the others, and Ada last.
    @Test(arguments: [4, 5])
    func theAuthorIsAskedFirstAtFourReadersAndTheSourceAtFive(readers: Int) async {
        let world = Self.world()
        let ada = await world.phone("Ada")
        let bob = await world.phone("Bob")
        var others: [AppPhone] = []
        for index in 0..<(readers - 2) { others.append(await world.phone("Member \(index)")) }
        let group = await world.group(owner: ada, members: [bob] + others)
        let picture = Self.picture
        bob.sleep()
        let post = await ada.post(photos: [picture], text: "Street party", to: .group(group))
        await world.settle()
        ada.goOffline()
        bob.wake()
        await world.settle()
        #expect(bob.sees(post), "from another member")
        #expect(await bob.shownTier(of: post) == "thumb")
        ada.comeOnline()
        await world.settle()

        bob.scrollTo(post)
        await world.settle()
        #expect(await bob.shownTier(of: post) == "screen")
        let asked = world.fabric.blobServersAsked(by: bob.me, for: picture.hash("screen"))
        if readers <= 4 {
            #expect(asked == [ada.me])
        } else {
            #expect(asked.first != ada.me)
            #expect(asked.last == ada.me)
            #expect(Set(asked.dropLast()) == Set(others.map(\.me)), "everyone else was asked before the author")
        }
    }

    /// Guard: six members look at the photo in the same moment while the author's phone reads
    /// slowly. Four are being served; the other two are told "busy", wait, and get it. "At once" is
    /// counted where the author's phone reads the bytes (the harness moves them in no time).
    @Test func theAuthorNeverServesMoreThanFourAtOnce() async {
        var media = Self.media()
        media.authorFirstUpTo = 64
        let world = Self.world(media: media)
        let ada = await world.phone("Ada")
        var viewers: [AppPhone] = []
        for index in 0..<6 { viewers.append(await world.phone("Viewer \(index)")) }
        let group = await world.group(owner: ada, members: viewers)
        let post = await ada.post(photos: [Self.picture], text: "Who left the gate open?", to: .group(group))
        await world.settle()
        for viewer in viewers { #expect(await viewer.shownTier(of: post) == "thumb", "\(viewer.name)") }

        ada.readGate.close()
        for viewer in viewers { viewer.scrollTo(post) }
        let gate = ada.readGate
        #expect(await poll { gate.waiting.value == 4 })
        await world.advance(seconds: 1)
        #expect(gate.waiting.value == 4, "four are being served, and only four")
        #expect(world.fabric.blobRequests.filter { $0.server == ada.me }.count == 6, "all six asked her")

        gate.open()
        await world.settle()
        await world.advance(seconds: 25)
        await world.settle()
        #expect(gate.peak.value == 4)
        for viewer in viewers { #expect(await viewer.shownTier(of: post) == "screen", "\(viewer.name)") }
        #expect(world.fabric.blobTransfers(from: ada.me) == 6, "each got it once")
        // What "busy" costs: the two who were turned away ask her again at most three more times each.
        #expect(world.fabric.blobRequests.filter { $0.server == ada.me }.count <= 6 + 2 * 3)
    }

    // MARK: - Text posts

    @Test func aTextPostBehavesExactlyAsBefore() async throws {
        let world = Self.world()
        let ada = await world.phone("Ada")
        let bob = await world.phone("Bob")
        await world.befriend(ada, bob)
        let deliveries = world.fabric.deliveries(to: bob.me)
        let pulls = world.fabric.pulls(by: bob.me)

        let post = ada.post("Just words")
        await world.advance(seconds: 1)
        ada.lockPhone()
        #expect(!(await ada.isOnAir), "no photo, no hold: off the air at once")
        #expect(ada.holdsAsked == 0)
        await world.settle()

        #expect(bob.sees(post))
        #expect(bob.feedItem(post)?.media.isEmpty == true)
        #expect(world.fabric.deliveries(to: bob.me) == deliveries + 1, "one packet")
        #expect(world.fabric.pulls(by: bob.me) == pulls, "and no pull")
        #expect(world.fabric.blobRequests.isEmpty)
        let record = try #require(try await bob.recordStore.record(post))
        #expect(!String(decoding: record.bytes, as: UTF8.self).contains("media"), "no media key in the record")
        #expect(await bob.blobStore.held().isEmpty)
        #expect(await ada.blobStore.held().isEmpty)
    }

    // MARK: - The composer's edges

    @Test func tenPhotosPostAndTheEleventhIsDropped() async throws {
        let world = Self.world()
        let ada = await world.phone("Ada")
        let bob = await world.phone("Bob")
        await world.befriend(ada, bob)
        let pictures = (1...11).map { Picture(seed: UInt8($0)) }

        await ada.pick(pictures.map(\.source))
        #expect(ada.composerPhotoError == "You can add up to 10 photos.")
        let post = await ada.tapPost(text: "The whole roll")
        await world.settle()
        #expect(bob.feedItem(post)?.media.count == 10)
        #expect(bob.feedItem(post)?.media.map { $0.tier("thumb")?.hash } == pictures.prefix(10).map { $0.hash("thumb") },
                "the first ten, in pick order")
        for index in 0..<10 {
            #expect(await bob.shownTier(of: post, photo: index) == "thumb", "photo \(index)")
        }
        #expect(await bob.shownTier(of: post, photo: 10) == nil)
        #expect(bob.blobAsks.isEmpty, "ten thumbnails came with the post")

        // A post of eleven signed by other software: its words show, its photos do not, and none
        // of them is fetched.
        await world.wait(seconds: 1)
        let now = UInt64(world.wallClock.value.timeIntervalSince1970 * 1000)
        let eleven = try photoPost(pictures.map(\.photo), text: "Eleven", by: ada.signer,
                                   scope: .circle(FriendsCircle.id(of: ada.me)), at: now)
        ada.store.send(.sync(.publish(eleven)))
        await world.settle()
        #expect(bob.feedItem(eleven.id)?.text == "Eleven")
        #expect(bob.feedItem(eleven.id)?.media.isEmpty == true)
        bob.scrollTo(eleven.id, post)
        await world.settle()
        #expect(bob.blobAsks.allSatisfy { $0.record == post }, "nothing is asked for the post of eleven")
    }

    /// Review Focus 4: one pick will not decode, one is too small for more than a thumbnail.
    @Test func anUnreadablePickIsDroppedAndASmallPhotoHasOneTier() async {
        let world = Self.world()
        let ada = await world.phone("Ada")
        let bob = await world.phone("Bob")
        await world.befriend(ada, bob)
        let picture = Self.picture
        let small = Picture(seed: 3, thumb: 150, screen: nil, full: nil)

        await ada.pick([picture.source, Picture.unreadable, small.source])
        #expect(ada.composerPhotoError == "One photo couldn't be read.")
        let post = await ada.tapPost()
        await world.settle()
        #expect(bob.feedItem(post)?.media.count == 2, "the rest of the post survives")
        #expect(bob.feedItem(post)?.text == "")

        bob.scrollTo(post)
        await world.settle()
        #expect(await bob.shownTier(of: post, photo: 0) == "screen")
        #expect(await bob.shownTier(of: post, photo: 1) == "thumb")
        bob.open(photo: 1, of: post)
        await world.settle()
        #expect(await bob.shownTier(of: post, photo: 1) == "thumb", "its one size, in the viewer too")
        #expect(!bob.hasRetryMark(of: post, photo: 1))
        #expect(bob.blobAsks.map(\.blob) == [picture.hash("screen")], "the one-tier photo is never asked for")
    }

    /// A screen size signed at the 300,000-byte cap is fetched; one byte over, it is treated as
    /// absent: never asked for, and the thumbnail stays with no retry mark.
    @Test(arguments: [0, 1])
    func aTierSignedOverItsCapIsNeverFetched(overBy: Int) async {
        let world = Self.world()
        let ada = await world.phone("Ada")
        let bob = await world.phone("Bob")
        await world.befriend(ada, bob)
        let picture = Picture(seed: 4, thumb: 200, screen: 300_000 + overBy, full: nil)
        let post = await ada.post(photos: [picture], text: "A very large photo")
        await world.settle()
        #expect(await bob.shownTier(of: post) == "thumb")

        bob.scrollTo(post)
        bob.open(of: post)
        await world.settle()
        if overBy == 0 {
            #expect(await bob.shownTier(of: post) == "screen")
            #expect(world.fabric.blobBytes(to: bob.me) == 300_000)
        } else {
            #expect(await bob.shownTier(of: post) == "thumb")
            #expect(bob.blobAsks.isEmpty)
            #expect(!bob.hasRetryMark(of: post))
        }
    }
}
