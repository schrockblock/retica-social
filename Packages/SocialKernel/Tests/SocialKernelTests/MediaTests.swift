import Foundation
import Testing
@testable import SocialKernel

/// A tier with a well-formed hash, distinct per `seed`.
func mediaTier(_ name: String, seed: UInt8 = 1, size: Int = 1_000) -> MediaTier {
    MediaTier(name: name, hash: Data(repeating: seed, count: 32), size: size, type: MediaTier.jpeg)
}

/// A valid photo entry, distinct per `seed`.
func mediaItem(seed: UInt8 = 1, tiers: [String] = ["thumb", "screen", "full"]) -> MediaItem {
    MediaItem(w: 2_560, h: 1_920, ph: Data(repeating: seed, count: 24),
              tiers: tiers.enumerated().map { mediaTier($1, seed: seed &+ UInt8($0)) })
}

/// What a post carries for its photos, and what makes a post publishable.
@Suite struct MediaTests {
    let limits = MediaLimits.standard

    @Test func theStandardNumbersAreThePlans() {
        #expect(limits.maxPhotos == 10)
        #expect(limits.thumb == TierSpec(name: "thumb", side: 320, maxBytes: 20_000))
        #expect(limits.screen == TierSpec(name: "screen", side: 1_600, maxBytes: 300_000))
        #expect(limits.full == TierSpec(name: "full", side: 2_560, maxBytes: 1_000_000))
        #expect(limits.maxServing == 4)
        #expect(limits.otherCandidates == 6)
        #expect(limits.authorFirstUpTo == 64)
        #expect(limits.prefetchBelow == 2)
        #expect(limits.cacheBudgetBytes == 500_000_000)
        #expect(limits.postHold == .seconds(30))
    }

    /// The literal is what the encoder gave for this post before photos existed.
    @Test func aTextPostEncodesExactlyAsBefore() throws {
        let bytes = try CanonicalJSON.encode(PostBody(text: "Hello / world"))
        #expect(String(decoding: bytes, as: UTF8.self) == #"{"blobs":[],"text":"Hello / world"}"#)
    }

    /// The literals are what the encoder gave before events existed (captured on the commit before
    /// `PostBody.event`): an ordinary post's signed bytes must never change.
    @Test func ordinaryPostsSignTheSameBytesAsBeforeEvents() throws {
        let text = try CanonicalJSON.encode(PostBody(text: "Tea at four / bring cups"))
        #expect(String(decoding: text, as: UTF8.self) == #"{"blobs":[],"text":"Tea at four / bring cups"}"#)
        let photo = try CanonicalJSON.encode(PostBody(text: "One photo", media: [mediaItem(seed: 1, tiers: ["thumb"])]))
        #expect(String(decoding: photo, as: UTF8.self) == #"{"blobs":[],"media":[{"h":1920,"ph":"AQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEB","tiers":[{"hash":"AQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQE=","name":"thumb","size":1000,"type":"image/jpeg"}],"w":2560}],"text":"One photo"}"#)
    }

    @Test func aPostWithoutMediaKeyDecodes() throws {
        let old = Data(#"{"blobs":[],"text":"Hello"}"#.utf8)
        let body = try JSONDecoder().decode(PostBody.self, from: old)
        #expect(body == PostBody(text: "Hello"))
        #expect(body.media.isEmpty)
    }

    @Test func mediaRoundTrips() throws {
        let body = PostBody(text: "Two photos", media: [mediaItem(seed: 1), mediaItem(seed: 9, tiers: ["thumb"])])
        let bytes = try CanonicalJSON.encode(body)
        #expect(String(decoding: bytes, as: UTF8.self).contains(#""media":[{"#))
        let decoded = try JSONDecoder().decode(PostBody.self, from: bytes)
        #expect(decoded == body)
        #expect(decoded.media[0].tier("screen") == mediaTier("screen", seed: 2))
        #expect(decoded.media[1].tier("screen") == nil)
        // Signed bytes are stable: encoding what was decoded gives the same bytes.
        #expect(try CanonicalJSON.encode(decoded) == bytes)
    }

    @Test func unknownTierNamesAreKept() throws {
        let item = mediaItem(tiers: ["thumb", "original", "full"])
        let bytes = try CanonicalJSON.encode(PostBody(text: "", media: [item]))
        let decoded = try JSONDecoder().decode(PostBody.self, from: bytes)
        #expect(decoded.media[0].tiers.map(\.name) == ["thumb", "original", "full"])
        #expect(decoded.media[0].tier("original") == mediaTier("original", seed: 2))
        #expect(decoded.media[0].tier("thumb") == mediaTier("thumb", seed: 1))
        #expect(decoded.media[0].isValid)
    }

    @Test func tenAreValid() {
        let ten = (0..<10).map { mediaItem(seed: UInt8($0 * 10)) }
        #expect(PostBody.isValid(text: "Holiday", media: ten, limits: limits))
    }

    @Test func elevenPhotosAreInvalid() {
        let eleven = (0..<11).map { mediaItem(seed: UInt8($0 * 10)) }
        #expect(!PostBody.isValid(text: "Holiday", media: eleven, limits: limits))
        // The number comes from the limits, not from the type.
        var two = limits
        two.maxPhotos = 2
        #expect(PostBody.isValid(text: "", media: Array(eleven.prefix(2)), limits: two))
        #expect(!PostBody.isValid(text: "", media: Array(eleven.prefix(3)), limits: two))
    }

    @Test func aPhotoWithNoTextIsValid() {
        #expect(PostBody.isValid(text: "", media: [mediaItem()], limits: limits))
        #expect(PostBody.isValid(text: "  \n ", media: [mediaItem()], limits: limits))
    }

    @Test func neitherTextNorPhotoIsInvalid() {
        #expect(!PostBody.isValid(text: "", media: [], limits: limits))
        #expect(!PostBody.isValid(text: " \n ", media: [], limits: limits))
        #expect(PostBody.isValid(text: "Hello", media: [], limits: limits))
    }

    @Test func textOverTheLimitIsInvalidWithOrWithoutAPhoto() {
        let atLimit = String(repeating: "a", count: 5_000)
        let over = atLimit + "a"
        #expect(PostBody.isValid(text: atLimit, media: [], limits: limits))
        #expect(PostBody.isValid(text: atLimit, media: [mediaItem()], limits: limits))
        #expect(!PostBody.isValid(text: over, media: [], limits: limits))
        #expect(!PostBody.isValid(text: over, media: [mediaItem()], limits: limits))
    }

    @Test func aShortHashIsInvalid() {
        var item = mediaItem()
        #expect(item.isValid)
        item.tiers[1].hash = Data(repeating: 7, count: 31)
        #expect(!item.isValid)
        item.tiers[1].hash = Data(repeating: 7, count: 33)
        #expect(!item.isValid)
        #expect(!PostBody.isValid(text: "Hello", media: [mediaItem(), item], limits: limits))
    }

    @Test func duplicateTierNamesAreInvalid() {
        let item = mediaItem(tiers: ["thumb", "screen", "thumb"])
        #expect(!item.isValid)
        #expect(!PostBody.isValid(text: "Hello", media: [item], limits: limits))
    }

    @Test func eachBoundOfAPhotoEntryIsChecked() {
        func changed(_ change: (inout MediaItem) -> Void) -> Bool {
            var item = mediaItem()
            change(&item)
            return item.isValid
        }
        #expect(changed { $0.w = 1 })
        #expect(!changed { $0.w = 0 })
        #expect(changed { $0.h = 20_000 })
        #expect(!changed { $0.h = 20_001 })
        #expect(changed { $0.ph = Data([1]) })
        #expect(!changed { $0.ph = Data() })
        #expect(changed { $0.ph = Data(repeating: 1, count: 64) })
        #expect(!changed { $0.ph = Data(repeating: 1, count: 65) })
        #expect(!changed { $0.tiers = [] })
        #expect(changed { $0.tiers = (0..<8).map { mediaTier("t\($0)", seed: UInt8($0)) } })
        #expect(!changed { $0.tiers = (0..<9).map { mediaTier("t\($0)", seed: UInt8($0)) } })
        #expect(changed { $0.tiers[0].size = 1 })
        #expect(!changed { $0.tiers[0].size = 0 })
    }
}
