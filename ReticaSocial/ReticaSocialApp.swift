import SwiftUI
import SocialUI

@main
struct ReticaSocialApp: App {
    private let launch = AppRuntime.build()

    var body: some Scene {
        WindowGroup {
            switch launch {
            case let .ready(store):
                AppView(store: store)
            case let .problem(title, message):
                LaunchProblemView(title: title, message: message)
            }
        }
    }
}
