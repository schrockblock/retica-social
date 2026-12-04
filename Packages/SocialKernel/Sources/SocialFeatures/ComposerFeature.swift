import Foundation
import ComposableArchitecture
import SocialKernel
import SocialNotify

/// One entry in the composer's audience menu.
public struct AudienceChoice: Equatable, Sendable, Identifiable {
    /// The scope's wire form.
    public var id: String { scope.wire }
    public var scope: SocialKernel.Scope
    public var label: String

    public init(scope: SocialKernel.Scope, label: String) {
        self.scope = scope
        self.label = label
    }
}

/// The "What's on your mind?" box: text, audience, and the live one-packet note.
///
/// Posting trims the text, checks it is 1 to 5,000 characters, signs a `post` record in the chosen
/// audience and hands it up as `delegate(.publish)`. It stores and sends nothing itself.
///
/// The audience is deliberately sticky: after posting it stays what I last picked, for the rest of
/// the session (posting clears only the text). A launch starts at Friends (`init`), and losing the
/// picked group (left, deleted) falls back to Friends.
@Reducer
public struct ComposerFeature {
    @ObservableState
    public struct State: Equatable {
        public var me: IdentityHash
        public var text: String
        public var audience: SocialKernel.Scope
        /// Public, Friends, then each group circle the parent passed in.
        public var choices: [AudienceChoice]
        /// Whether the post as typed (trimmed) fits one packet and so travels inline.
        public var fitsOnePacket: Bool
        /// Set inside a group: the audience is that circle and there is no menu.
        public var fixedAudience: SocialKernel.Scope?
        public var error: String?

        public init(me: IdentityHash, text: String = "", groups: [Circle] = [],
                    fixedAudience: SocialKernel.Scope? = nil) {
            self.me = me
            self.text = text
            self.fixedAudience = fixedAudience
            choices = Self.choices(me: me, groups: groups)
            audience = fixedAudience ?? .circle(FriendsCircle.id(of: me))
            // Recomputed with the real signer and clock on the first edit.
            fitsOnePacket = true
            error = nil
        }

        static func choices(me: IdentityHash, groups: [Circle]) -> [AudienceChoice] {
            [
                AudienceChoice(scope: .publicLog(me), label: "Public"),
                AudienceChoice(scope: .circle(FriendsCircle.id(of: me)), label: FriendsCircle.name),
            ] + groups
                .filter { ($0.kind == .group || $0.kind == .open) && !$0.dissolved }
                .sorted { $0.name != $1.name ? $0.name < $1.name : $0.id < $1.id }
                .map { AudienceChoice(scope: .circle($0.id), label: label(of: $0)) }
        }

        /// A private group's name, or "<Name> (public)" for a public group.
        public static func label(of group: Circle) -> String {
            group.kind == .open ? "\(group.name) (public)" : group.name
        }

        /// The label of the current audience.
        public var audienceLabel: String {
            choices.first { $0.scope == audience }?.label ?? FriendsCircle.name
        }

        /// True when the trimmed text is a postable length.
        public var canPost: Bool { PostBody.validText(text) != nil }
    }

    public enum Action: BindableAction {
        case binding(BindingAction<State>)
        case audienceSelected(SocialKernel.Scope)
        /// The group circles I belong to changed.
        case groupsChanged([Circle])
        case postTapped
        case delegate(Delegate)

        @CasePathable
        public enum Delegate: Equatable {
            /// A signed `post` record, to store and send.
            case publish(RecordEnvelope)
        }
    }

    public static let invalidTextMessage = "Write 1 to 5,000 characters."
    public static let signingFailedMessage = "The post could not be signed."

    @Dependency(\.signer) var signer
    @Dependency(\.date.now) var now

    public init() {}

    public var body: some ReducerOf<Self> {
        BindingReducer()
        Reduce { state, action in
            switch action {
            case .binding:
                state.error = nil
                refit(&state)
                return .none

            case let .audienceSelected(scope):
                guard state.fixedAudience == nil, state.choices.contains(where: { $0.scope == scope }) else {
                    return .none
                }
                state.audience = scope
                refit(&state)
                return .none

            case let .groupsChanged(groups):
                state.choices = State.choices(me: state.me, groups: groups)
                if state.fixedAudience == nil, !state.choices.contains(where: { $0.scope == state.audience }) {
                    state.audience = .circle(FriendsCircle.id(of: state.me))
                }
                refit(&state)
                return .none

            case .postTapped:
                guard let text = PostBody.validText(state.text) else {
                    state.error = Self.invalidTextMessage
                    return .none
                }
                guard let envelope = sign(text, in: state.audience) else {
                    state.error = Self.signingFailedMessage
                    return .none
                }
                state.text = ""
                state.error = nil
                state.fitsOnePacket = true
                return .send(.delegate(.publish(envelope)))

            case .delegate:
                return .none
            }
        }
    }

    private var nowMillis: UInt64 { UInt64(max(0, now.timeIntervalSince1970 * 1000)) }

    private func sign(_ text: String, in scope: SocialKernel.Scope) -> RecordEnvelope? {
        guard let record = try? signer.sign(PostBody(text: text), kind: .post, scope: scope, issuedAt: nowMillis)
        else { return nil }
        return RecordEnvelope(record)
    }

    private func refit(_ state: inout State) {
        let trimmed = state.text.trimmingCharacters(in: .whitespacesAndNewlines)
        // Nothing to send yet: say the reassuring thing.
        guard !trimmed.isEmpty else {
            state.fitsOnePacket = true
            return
        }
        guard trimmed.count <= PostBody.textLimit.upperBound,
              let envelope = sign(trimmed, in: state.audience)
        else {
            state.fitsOnePacket = false
            return
        }
        state.fitsOnePacket = Self.fitsOnePacket(envelope)
    }

    /// The live client's inline/nudge decision: the record travels whole in one packet.
    public static func fitsOnePacket(_ record: RecordEnvelope) -> Bool {
        SyncPacket.inline(recordJSON: record.bytes)
            .encoded(signingWith: { _ in Data(count: 64) }, recipientSyncHash: Data(count: 16)) != nil
    }
}
