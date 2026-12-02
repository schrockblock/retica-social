import Foundation
import Testing
@testable import SocialNotify

/// Push only works if the app and its notification service extension are signed with the shared
/// app group (inbox, snapshot), the shared keychain group (the identity) and, for the app, APNs.
/// These read the checked-in files from the repo by path, as Nbhd's `EntitlementsConfigTests` does.
@Suite struct EntitlementsConfigTests {
    /// Tests/SocialNotifyTests/<this file> -> the repo root, five levels up.
    static let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()    // SocialNotifyTests
        .deletingLastPathComponent()    // Tests
        .deletingLastPathComponent()    // SocialKernel
        .deletingLastPathComponent()    // Packages
        .deletingLastPathComponent()    // ReticaSocial
    static let keychainEntitlement = "$(AppIdentifierPrefix)co.lithobyte.reticulum.identity"

    static func plist(_ relativePath: String) throws -> [String: Any] {
        let data = try Data(contentsOf: repoRoot.appending(path: relativePath))
        return try #require(try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
    }

    @Test func appDeclaresPushTheAppGroupAndTheKeychainGroup() throws {
        let entitlements = try Self.plist("ReticaSocial/ReticaSocial.entitlements")
        #expect(entitlements["aps-environment"] as? String == "development")
        #expect(entitlements["com.apple.security.application-groups"] as? [String] == ["group.co.lithobyte.ReticaSocial"])
        #expect(entitlements["keychain-access-groups"] as? [String] == [Self.keychainEntitlement])
    }

    @Test func macAppDeclaresTheAppGroupAndTheKeychainGroup() throws {
        let entitlements = try Self.plist("ReticaSocial/ReticaSocial-macOS.entitlements")
        #expect(entitlements["com.apple.security.application-groups"] as? [String] == ["group.co.lithobyte.ReticaSocial"])
        #expect(entitlements["keychain-access-groups"] as? [String] == [Self.keychainEntitlement])
    }

    /// The extension reads the inbox and snapshot (app group) and the identity (keychain group). It
    /// must not claim the filtering entitlement until Apple grants it: signing would fail.
    @Test func extensionSharesBothGroupsWithoutFiltering() throws {
        let entitlements = try Self.plist("ReticaSocialNotificationService/ReticaSocialNotificationService.entitlements")
        #expect(entitlements["com.apple.security.application-groups"] as? [String] == ["group.co.lithobyte.ReticaSocial"])
        #expect(entitlements["keychain-access-groups"] as? [String] == [Self.keychainEntitlement])
        #expect(entitlements["com.apple.developer.usernotifications.filtering"] == nil)
        #expect(entitlements["aps-environment"] == nil)
    }

    /// The code's constants name the groups the entitlements grant, in both processes.
    @Test(arguments: ["ReticaSocial/ReticaSocial.entitlements",
                      "ReticaSocialNotificationService/ReticaSocialNotificationService.entitlements"])
    func constantsMatchTheEntitlements(_ path: String) throws {
        let entitlements = try Self.plist(path)
        #expect(entitlements["com.apple.security.application-groups"] as? [String] == [SocialConfig.appGroupID])
        let keychain = try #require((entitlements["keychain-access-groups"] as? [String])?.first)
        #expect(keychain.replacingOccurrences(of: "$(AppIdentifierPrefix)", with: "HK6WSAR793.")
                == SocialConfig.keychainAccessGroup)
    }

    /// The app's partial Info.plist (merged into the generated one) lets APNs wake it.
    @Test func appDeclaresTheRemoteNotificationBackgroundMode() throws {
        let info = try Self.plist("ReticaSocial/Info.plist")
        #expect(info["UIBackgroundModes"] as? [String] == ["remote-notification"])
    }

    /// The extension is a notification service whose principal class is `NotificationService`.
    @Test func extensionInfoPlistNamesTheNotificationService() throws {
        let info = try Self.plist("ReticaSocialNotificationService/Info.plist")
        let ext = try #require(info["NSExtension"] as? [String: Any])
        #expect(ext["NSExtensionPointIdentifier"] as? String == "com.apple.usernotifications.service")
        #expect(ext["NSExtensionPrincipalClass"] as? String == "$(PRODUCT_MODULE_NAME).NotificationService")
    }
}
