import SwiftUI
import ComposableArchitecture
import SocialFeatures
import SocialKernel

/// The Friends tab: Requests (Accept, Ignore), Sent, Friends; "My code" and "Scan" in the toolbar.
/// Any person row opens their profile on this tab's stack.
public struct FriendsView: View {
    @Bindable var store: StoreOf<FriendsFeature>

    public init(store: StoreOf<FriendsFeature>) {
        self.store = store
    }

    public var body: some View {
        NavigationStack(path: $store.scope(state: \.path, action: \.path)) {
            list
                .navigationTitle("Friends")
                .toolbar { toolbar }
        } destination: { profileStore in
            ProfileView(store: profileStore)
        }
        .sheet(isPresented: $store.isShowingMyCode) {
            NavigationStack {
                myCode
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { store.isShowingMyCode = false }
                                .accessibilityIdentifier("myCode.done")
                        }
                    }
            }
        }
        .sheet(isPresented: $store.isShowingScanner) {
            NavigationStack {
                QRScannerView(
                    check: { [me = store.me] payload in FriendsFeature.scanCheck(payload, me: me) },
                    onScanned: { payload in store.send(.codeScanned(payload)) }
                )
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { store.isShowingScanner = false }
                            .accessibilityIdentifier("scanner.cancel")
                    }
                }
            }
        }
        .alert(
            "Friend request not sent",
            isPresented: Binding(
                get: { store.refusal != nil },
                set: { if !$0 { store.send(.refusalDismissed) } }
            ),
            presenting: store.refusal
        ) { _ in
            Button("OK", role: .cancel) { store.send(.refusalDismissed) }
        } message: { message in
            Text(message)
        }
    }

    @ViewBuilder
    private var myCode: some View {
        if let contact = store.myContact {
            MyCodeView(contact: contact, name: store.people.name(of: store.me))
        } else {
            ContentUnavailableView(
                "No code", systemImage: "qrcode",
                description: Text("Your ID's key isn't available."))
                .navigationTitle("My code")
        }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            Button {
                store.send(.scanTapped)
            } label: {
                Label("Scan", systemImage: "qrcode.viewfinder")
            }
            .accessibilityIdentifier("friends.scan")
        }
        ToolbarItem(placement: .primaryAction) {
            Button {
                store.send(.myCodeTapped)
            } label: {
                Label("My code", systemImage: "qrcode")
            }
            .accessibilityIdentifier("friends.myCode")
        }
    }

    private var list: some View {
        List {
            let incoming = store.visibleIncoming
            if !incoming.isEmpty {
                Section("Requests") {
                    ForEach(incoming, id: \.self) { person in
                        PersonRow(name: store.people.name(of: person), person: person, subtitle: "Wants to be friends") {
                            store.send(.openProfile(person))
                        } trailing: {
                            Button("Accept") { store.send(.accept(person)) }
                                .buttonStyle(.borderedProminent)
                                .accessibilityIdentifier("friends.accept")
                            Button("Ignore") { store.send(.ignore(person)) }
                                .buttonStyle(.bordered)
                                .accessibilityIdentifier("friends.ignore")
                        }
                    }
                }
            }

            if !store.book.outgoing.isEmpty {
                Section("Sent") {
                    ForEach(store.book.outgoing, id: \.self) { person in
                        PersonRow(name: store.people.name(of: person), person: person, subtitle: "Requested") {
                            store.send(.openProfile(person))
                        }
                    }
                }
            }

            Section("Friends") {
                let friends = store.sortedFriends
                if friends.isEmpty {
                    Text("Scan a friend's code to add them.")
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("friends.empty")
                } else {
                    ForEach(friends, id: \.self) { person in
                        PersonRow(name: store.people.name(of: person), person: person) {
                            store.send(.openProfile(person))
                        }
                    }
                }
            }
        }
    }
}
