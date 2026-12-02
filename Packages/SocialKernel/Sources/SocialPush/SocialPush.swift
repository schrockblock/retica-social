@_exported import ReTiCAPush
import Foundation
import SocialNotify
#if os(iOS)
import UIKit
import UserNotifications
#endif

/// The push hub ReticaSocial registers with: Gaefu's rns-push. The relay is the TCP node the app
/// must be connected to directly (the hub refuses a registration Link relayed by another node), and
/// the registration destination is the hub's `rnspush.registration`. The one place these live.
public enum SocialPushHub {
    public static let host = "gaefu.ddns.net"
    public static let port = 4242
    /// The hub's `rnspush.registration` destination, 32 lowercase hex characters.
    public static let registrationHex = "ef92bcaeb90947a9fc2228affabdce13"
}

#if os(iOS)
extension PushPlatform {
    /// Alert permission through UserNotifications, the token through UIKit; the token itself
    /// arrives in the app delegate. A copy of ReTiCAMsgr's `PushPlatform+UIKit.swift`.
    public static let uiKit = PushPlatform(
        requestAuthorization: {
            (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])) ?? false
        },
        registerForRemoteNotifications: {
            await MainActor.run { UIApplication.shared.registerForRemoteNotifications() }
        },
        unregisterForRemoteNotifications: {
            await MainActor.run { UIApplication.shared.unregisterForRemoteNotifications() }
        })
}
#endif

extension PushFeature.State {
    /// Push registration for ReticaSocial: the hub watches our `reticasocial.sync` destination
    /// (`SocialConfig.pushAspects`, never the messaging app's `lxmf.delivery`), and the identity
    /// the extension reads lives in the shared keychain group. Copied from Nbhd's `.nbhd(...)`.
    public static func social(syncDestination: Data, storage: PushStorage) -> Self {
        #if DEBUG
        let environment: PushEnvironment = .sandbox
        #else
        let environment: PushEnvironment = .production
        #endif
        return Self(
            destinationHash: syncDestination,
            aspects: SocialConfig.pushAspects,
            appName: "ReticaSocial",
            bundleID: SocialConfig.bundleID,
            environment: environment,
            storage: storage,
            keychainService: SocialConfig.keychainService,
            keychainAccessGroup: SocialConfig.keychainAccessGroup)
    }
}
