import Foundation

/// Identifiers shared by the app and its notification service extension. Wire and config values:
/// FROZEN once shipped.
public enum SocialConfig {
    public static let bundleID = "co.lithobyte.ReticaSocial"
    public static let appGroupID = "group.co.lithobyte.ReticaSocial"
    /// The shared Reticulum identity's keychain item (shared with ReticaMsgr and Nbhd).
    public static let keychainService = "reticulum.identity"
    /// Must equal `$(AppIdentifierPrefix)co.lithobyte.reticulum.identity` from the entitlements.
    public static let keychainAccessGroup = "HK6WSAR793.co.lithobyte.reticulum.identity"
    /// The app's own Reticulum destination is `reticasocial.sync`. Never `lxmf.delivery`, which
    /// belongs to ReticaMsgr.
    public static let appName = "reticasocial"
    public static let aspects = ["sync"]
    /// The aspect set the Gaefu hub watches for push wake-ups.
    public static let pushAspects = ["reticasocial", "sync"]
    /// Link request path for have-set sync.
    public static let syncRequestPath = "reticasocial/sync"
}
