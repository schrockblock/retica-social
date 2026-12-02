# Push notifications: setup and owner steps

ReticaSocial registers its `reticasocial.sync` destination with Gaefu's rns-push hub through
ReTiCAPush's `PushFeature`. When the app is in the background its relay socket is closed, the hub
goes dormant, and packets for that destination arrive as APNs pushes. The notification service
extension stashes them in the app-group inbox and decides the banner on the device; the app drains
the inbox into the mesh the next time it runs.

Push is iOS only. The Mac app registers for nothing (no macOS APNs entitlement, no extension on
macOS) and keeps its socket open while it runs.

## What is in the repo

| Piece | Where |
|---|---|
| Hub constants (relay `gaefu.ddns.net:4242`, hub `ef92bcaeb90947a9fc2228affabdce13`), `PushFeature.State.social`, `PushPlatform.uiKit` | `Packages/SocialKernel/Sources/SocialPush/SocialPush.swift` |
| Registration over the mesh (held while offline), inbox drain into `MeshClient.injectPushed` | `Packages/SocialKernel/Sources/SocialFeatures/PushRouting.swift` |
| Stash-then-judge pipeline the extension runs | `Packages/SocialKernel/Sources/SocialNotify/SocialPushHandler.swift` |
| App delegate (token, background wake, notification callbacks) | `ReticaSocial/AppDelegate.swift` |
| Push wake hold (start the mesh, drain, stop again) | `MeshHost.pushWake(hold:)` in `ReticaSocial/AppRuntime.swift` |
| `UIBackgroundModes` = `remote-notification` | `ReticaSocial/Info.plist` (merged into the generated Info.plist) |
| App entitlements: `aps-environment` development, app group, keychain group | `ReticaSocial/ReticaSocial.entitlements` |
| Extension target `ReticaSocialNotificationService` (`co.lithobyte.ReticaSocial.NotificationService`) | `ReticaSocialNotificationService/`, `ReticaSocial.xcodeproj/project.xcproj` |

Registration: aspects `["reticasocial","sync"]`, bundle id `co.lithobyte.ReticaSocial`, APNs
environment `sandbox` in Debug builds and `production` in Release builds. The registration Link
must reach the hub over the app's own TCP connection to `gaefu.ddns.net:4242` (the hub refuses a
relayed Link), so Gaefu must stay in the relay list for push to register.

## Owner steps

### 1. Allow-list the app on Gaefu's rns-push

The hub only pushes for bundle ids and aspect sets on its allow-list. On Gaefu, in the rns-push
configuration, add:

- bundle id `co.lithobyte.ReticaSocial`
- aspects `["reticasocial", "sync"]` for that bundle id
- both APNs environments (`sandbox` for Debug builds from Xcode, `production` for TestFlight and
  the App Store), using the APNs auth key of team `HK6WSAR793`

Restart rns-push. Until this is done every registration answers `bundle_not_allowed`.

### 2. Register the identifiers in the developer portal (team HK6WSAR793)

Automatic signing in Xcode does most of this on the first device build; check it did:

1. App group `group.co.lithobyte.ReticaSocial` exists.
2. App ID `co.lithobyte.ReticaSocial` has **Push Notifications** and **App Groups**
   (`group.co.lithobyte.ReticaSocial`) enabled.
3. App ID `co.lithobyte.ReticaSocial.NotificationService` exists with **App Groups**
   (`group.co.lithobyte.ReticaSocial`).
4. The keychain group `HK6WSAR793.co.lithobyte.reticulum.identity` needs no portal entry (it is
   the team prefix plus a name), but both targets carry it in their entitlements.

### 3. Request the notification filtering entitlement

`com.apple.developer.usernotifications.filtering` lets the extension hide a push entirely (a
reaction, a roster change, a blocked or unknown sender). Without it iOS shows a banner for every
push, so until it is granted the extension shows "New activity" where it would show nothing.

Only the Account Holder of team `HK6WSAR793` can submit the request:
https://developer.apple.com/contact/request/notification-service

| Field | Value |
|---|---|
| App name | ReticaSocial |
| App bundle ID | `co.lithobyte.ReticaSocial` |
| Extension bundle ID | `co.lithobyte.ReticaSocial.NotificationService` |
| Team | `HK6WSAR793` |
| Category | end-to-end encrypted messaging |

Suggested description: ReticaSocial is a social network on the Reticulum mesh. Every post, comment
and friend request is encrypted end to end to the recipient's identity; the push relay forwards
opaque encrypted packets and cannot tell who sent them or what they are. The Notification Service
Extension decrypts each packet on the device and decides whether it is worth a notification: a
friend's post or comment shows a banner, while reactions, membership changes and anything from a
blocked or unknown sender must not. The server cannot decide this because it cannot decrypt the
payload, and the app cannot because it is not running.

After Apple grants it (ReTiCAMsgr's `docs/notification-filtering-entitlement.md` has the details):

1. Make sure the extension's provisioning profile carries it (regenerate the profile, or a manual
   profile with "NSE Filtering" under Additional Entitlements).
2. In `ReticaSocialNotificationService/ReticaSocialNotificationService.entitlements`, remove the
   comment markers around the `com.apple.developer.usernotifications.filtering` key.
3. In `ReticaSocialNotificationService/NotificationService.swift`, set
   `filteringEntitlementGranted = true`. Do both in one change.
4. Update `extensionSharesBothGroupsWithoutFiltering` in
   `Packages/SocialKernel/Tests/SocialNotifyTests/EntitlementsConfigTests.swift`, which pins the key
   as absent.
5. Build for a device and check the signed extension:
   `codesign -d --entitlements - <app>/PlugIns/ReticaSocialNotificationService.appex`

### 4. Release builds

The entitlements file says `aps-environment` = `development`; distribution signing replaces it with
`production`. Release builds register as `production`, so a Release build run from Xcode with a
development profile registers the wrong environment and gets no pushes. Use Debug from Xcode,
Release only through TestFlight or the App Store.

## End-to-end check (needs steps 1 and 2 and two iPhones)

Not verified in this repo: it needs the allow-list and real devices.

1. Install a Debug build on phone A and phone B; onboard both; make them friends.
2. On phone A, allow notifications when asked (right after onboarding). Phone A registers when the
   mesh is online; a registration that failed in transit retries when the mesh reconnects (a hub
   refusal does not).
3. Send phone A to the background (the relay socket closes).
4. On phone B, post a short text to Friends. Phone A shows "<B's name> posted" with the text.
5. Open phone A: the post is in the feed once, without phone B having to stay online.
6. Lock phone A, reboot it and do not unlock; post again from B. The banner reads "New activity"
   (the extension cannot read the identity before first unlock) and the post appears after unlock
   and opening the app.

Simulator note: `xcrun simctl push` delivers the payload but did not run the extension on the iOS
27.2 simulator (the banner kept the hub's "New message" title), so the extension's behaviour on a
device is untested.
