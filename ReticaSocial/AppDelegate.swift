#if os(iOS)
import Foundation
import UIKit
import UserNotifications
import SocialFeatures
import SocialNotify
import SocialPush

/// The UIKit side of push: the APNs device token, background wakes and the notification-center
/// callbacks, forwarded to the push child of the one launch (`AppLaunch.shared`). Notification
/// permission is asked by `PushFeature` once onboarding is done, not here. Adapted from Nbhd's and
/// ReTiCAMsgr's `AppDelegate`.
///
/// iOS only: the Mac app registers for no pushes (no `com.apple.developer.aps-environment`, no
/// extension on macOS), and it is never suspended while open.
final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        return true
    }

    // MARK: Token

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        AppLaunch.shared.mesh?.sendPush(.deviceToken(deviceToken))
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        AppLaunch.shared.mesh?.sendPush(.deviceTokenFailed(error.localizedDescription))
    }

    // MARK: Background wake (content-available)

    /// Stash the push's packets first (the extension normally did already; appending the same bytes
    /// again is a no-op), then run the mesh for a while so it reconnects and drains the inbox, and
    /// stop it again if the app is still in the background.
    func application(_ application: UIApplication,
                     didReceiveRemoteNotification userInfo: [AnyHashable: Any]) async -> UIBackgroundFetchResult {
        let stashed = Self.stash(userInfo)
        // `AppLaunch.shared` builds the store if no scene has yet (a background launch); with no
        // ready identity (locked before first unlock, missing) the packets wait for the next launch.
        await AppLaunch.shared.mesh?.pushWake()
        return stashed > 0 ? .newData : .noData
    }

    // MARK: UNUserNotificationCenterDelegate

    /// In the foreground the feed shows the content once drained: no banner, drain now.
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        Self.stash(notification.request.content.userInfo)
        await AppLaunch.shared.mesh?.pushWake(hold: .zero)
        return []
    }

    /// A banner tap opens the app (the scene going active starts the mesh); stash and drain.
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        Self.stash(response.notification.request.content.userInfo)
        await AppLaunch.shared.mesh?.pushWake(hold: .zero)
    }

    /// Appends a push's raw packets to the app-group inbox; returns how many the payload carried (0
    /// for a push without a valid `rns` block, or without the app group).
    @discardableResult
    static func stash(_ userInfo: [AnyHashable: Any]) -> Int {
        guard let inbox = PushStorage.appGroup(SocialConfig.appGroupID)?.inbox,
              let packets = try? PushPayload.decode(userInfo), !packets.isEmpty
        else { return 0 }
        for raw in packets { _ = try? inbox.append(raw) }
        return packets.count
    }
}
#endif
