import SwiftUI
import SocialUI

@main
struct ReticaSocialApp: App {
    private let launch = AppRuntime.build()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            switch launch {
            case let .ready(store, mesh):
                AppView(store: store)
                    .onChange(of: scenePhase, initial: true) { _, phase in
                        // Active: dial, register, announce, catch up. Background: close the
                        // sockets so the hub goes dormant and pushes. Inactive is a passing state.
                        switch phase {
                        case .active: mesh?.setActive(true)
                        case .background: mesh?.setActive(false)
                        default: break
                        }
                    }
            case let .problem(title, message):
                LaunchProblemView(title: title, message: message)
            }
        }
    }
}
