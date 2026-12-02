import SwiftUI
import SocialKernel

/// A person in any list: initials avatar and name, tapping anywhere on the row opens their profile.
/// The single route to a profile (and so to Add Friend) from friends lists, and later from groups
/// and comments.
public struct PersonRow<Trailing: View>: View {
    let name: String
    let person: IdentityHash?
    let subtitle: String?
    let action: () -> Void
    let trailing: Trailing

    public init(
        name: String,
        person: IdentityHash? = nil,
        subtitle: String? = nil,
        action: @escaping () -> Void,
        @ViewBuilder trailing: () -> Trailing
    ) {
        self.name = name
        self.person = person
        self.subtitle = subtitle
        self.action = action
        self.trailing = trailing()
    }

    public var body: some View {
        HStack(spacing: 12) {
            Button(action: action) {
                HStack(spacing: 12) {
                    PersonAvatar(name: name, person: person, size: 40)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(name)
                            .font(.body)
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        if let subtitle {
                            Text(subtitle)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Opens their profile")
            trailing
        }
    }
}

extension PersonRow where Trailing == EmptyView {
    public init(name: String, person: IdentityHash? = nil, subtitle: String? = nil, action: @escaping () -> Void) {
        self.init(name: name, person: person, subtitle: subtitle, action: action) { EmptyView() }
    }
}

/// The one avatar in the app (rows, profiles, post cards, comments, the composer): a coloured
/// circle with up to two initials. Adapted from ReTiCAMsgr's `BrandAvatar` and
/// `IconAvatar.initials`: the first letter or digit of each of the first two words.
///
/// The colour comes from the person's ID when given, so it stays put when they rename themselves;
/// otherwise from the name.
public struct PersonAvatar: View {
    let name: String
    let person: IdentityHash?
    let size: CGFloat

    public init(name: String, person: IdentityHash? = nil, size: CGFloat = 40) {
        self.name = name
        self.person = person
        self.size = size
    }

    public var body: some View {
        ZStack {
            Circle().fill(Self.color(for: name, person: person).gradient)
            if let initials = Self.initials(name) {
                Text(initials)
                    .font(.system(size: size * 0.4, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white)
            } else {
                Image(systemName: "person.fill")
                    .font(.system(size: size * 0.45))
                    .foregroundStyle(.white)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    static func initials(_ name: String) -> String? {
        let initials = name.split(separator: " ")
            .compactMap { $0.first(where: { $0.isLetter || $0.isNumber }) }
            .prefix(2)
            .map(String.init)
            .joined()
            .uppercased()
        return initials.isEmpty ? nil : initials
    }

    /// A stable colour per person (else per name), so a person keeps theirs across screens.
    static func color(for name: String, person: IdentityHash? = nil) -> Color {
        let palette: [Color] = [.blue, .indigo, .purple, .pink, .orange, .teal, .green, .cyan]
        if let person {
            let sum = person.bytes.prefix(4).reduce(0) { ($0 &* 31 &+ Int($1)) & 0xFFFF }
            return palette[sum % palette.count]
        }
        let sum = name.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0xFFFF }
        return palette[sum % palette.count]
    }
}

/// The post card's name for `PersonAvatar` (one implementation; kept so existing call sites read
/// the same).
public typealias InitialsAvatar = PersonAvatar
