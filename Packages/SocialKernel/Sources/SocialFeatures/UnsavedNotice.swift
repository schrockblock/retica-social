import Foundation
import SocialKernel

/// What the person is told when something they did could not be stored: nothing of it was sent, and
/// they may try again or let it go.
public struct UnsavedNotice: Equatable, Sendable {
    public var title: String
    public var message: String
    /// "Discard" when letting go takes something off the screens (a post, comment, reaction,
    /// answer, event change or deletion). "Not Now" for any other change, which stays in effect until the app quits.
    public var letGo: String

    public static let retry = "Try Again"

    /// nil when nothing is unsaved. `refused`: every one of them was turned down, not failed.
    init?(records: [RecordEnvelope], refused: Bool) {
        guard !records.isEmpty else { return nil }
        // A list or card written along with a post is not something the person did.
        let seen = records.filter { FeedFeature.State.foldedKinds.contains($0.kind) }
        title = switch seen.count {
        case 0: "Your change wasn't saved"
        case 1: Self.title(for: seen[0].kind)
        default: "Some changes weren't saved"
        }
        let why = refused
            ? "You may no longer be able to do this there."
            : "This device may be out of storage."
        message = "\(why) Nothing was sent, and it will be lost if you quit the app."
        letGo = seen.isEmpty ? "Not Now" : "Discard"
    }

    private static func title(for kind: RecordKind) -> String {
        switch kind {
        case .post: "Your post wasn't saved"
        case .comment: "Your comment wasn't saved"
        case .reaction: "Your reaction wasn't saved"
        case .rsvp: "Your answer wasn't saved"
        case .eventEdit: "Your event change wasn't saved"
        default: "It wasn't deleted"
        }
    }
}

extension AppFeature.State {
    /// Everything I did that is not stored, oldest first. What waits for the stored rosters counts
    /// once reading them has failed.
    var unsavedRecords: [RecordEnvelope] {
        sync.unsaved.map(\.record) + (sync.bookLoadFailed ? awaitingBook : [])
    }

    /// The alert to show now, if any.
    public var unsavedNotice: UnsavedNotice? {
        guard sync.unsavedNoticeDue else { return nil }
        return UnsavedNotice(records: unsavedRecords,
                             refused: !sync.bookLoadFailed && sync.unsaved.allSatisfy { $0.before == nil })
    }
}
