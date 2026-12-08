# Zapiack for iOS

The one Zapiack package for iOS apps. Push notifications are in it today; new Zapiack products arrive in the same package.

Swift package. iOS 13 and later.

## Install

In Xcode: **File → Add Package Dependencies**, then add this package. Link `Zapiack` to your app target (it brings in everything Zapiack offers on iOS, push first) and `ZapiackNotificationExtension` to a Notification Service Extension target.

## Set up

1. Turn on **Push Notifications** and **Background Modes → Remote notifications** for the app.
2. Add an **App Group** (for example `group.com.example.app`) to **both** the app and the extension. This is how the two share your app key and the events waiting to be sent.
3. Add a **Notification Service Extension** target and make its class a subclass:

```swift
import ZapiackNotificationExtension

class NotificationService: ZapiackNotificationService {
    override var appGroup: String { "group.com.example.app" }
}
```

The extension reports that a push arrived, shows its picture, and adds its buttons. Without it pushes still show; they just carry no arrival report, picture or buttons.

4. In the app:

```swift
import Zapiack

func application(_ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
    ZapiackPush.shared.configure(appKey: "pk_…", appGroup: "group.com.example.app")
    UNUserNotificationCenter.current().delegate = self
    return true
}

func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken token: Data) {
    ZapiackPush.shared.didRegisterForRemoteNotifications(deviceToken: token)
}

func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
    if let tap = ZapiackPush.shared.handle(response), let link = tap.link {
        // route to `link`
    }
}
```

Ask for permission when it makes sense for your users:

```swift
let allowed = await ZapiackPush.shared.requestPermission()
```

## Live Activities (template timers and progress)

A Zapiack push template with a timer or a progress bar can start a Live Activity: it sits on the lock screen and in the Dynamic
Island and counts down by itself, with no further push. iOS 17.2 or later; on older versions the same push arrives as a normal
notification.

1. Add a **Widget Extension** target, link `ZapiackLiveActivity` to it, and include the widget in its bundle:

```swift
import WidgetKit
import SwiftUI
import ZapiackLiveActivity

@main
struct Widgets: WidgetBundle {
    var body: some Widget { ZapiackLiveActivityWidget() }
}
```

2. In the **app's** Info.plist set `NSSupportsLiveActivities` to `YES`.
3. After `configure`, turn them on:

```swift
ZapiackPush.shared.enableLiveActivities()
```

The app then registers a push-to-start token with Zapiack, and template pushes with live parts start an activity on this phone.
Your APNs key needs no change: Live Activities use the same key.

## Designed layouts (long-press)

A Zapiack push template laid out in the builder's canvas has its own layout. iOS draws its banner itself from the title, body and
picture; the full layout shows when someone presses and holds the notification, through a Notification Content Extension. iOS 16
or later.

1. Add a **Notification Content Extension** target and link `ZapiackNotificationContent` to it. Make its class a subclass:

```swift
import ZapiackNotificationContent

class NotificationViewController: ZapiackNotificationViewController {}
```

2. In the extension's Info.plist, under `NSExtension > NSExtensionAttributes`, set:
   - `UNNotificationExtensionCategory` to `zapiack-layout`
   - `UNNotificationExtensionDefaultContentHidden` to `YES` (the layout replaces the plain title and body)
   - `UNNotificationExtensionInitialContentSizeRatio` to `0.5`

3. Delete the storyboard Xcode adds and remove `NSExtensionMainStoryboard`; set `NSExtensionPrincipalClass` to
   `$(PRODUCT_MODULE_NAME).NotificationViewController` instead.

The template's buttons show as iOS's own list under the layout, and reach the app through `ZapiackPush.shared.handle(response)`
like any other Zapiack button. Templates with a timer or progress also draw the same layout in their Live Activity.

## Users, tags and goals

```swift
ZapiackPush.shared.login("user_123")
ZapiackPush.shared.logout()
ZapiackPush.shared.addTags(["plan": .string("pro")])

ZapiackPush.shared.screen("OrderDetails")          // credited to the push the user tapped
ZapiackPush.shared.track("purchase", properties: ["total": .number(49)])
```

Screens and goals are credited to a push only for a short window after it is tapped.

## Realtime

Live messages over one WebSocket: chat, live updates, presence, and signalling for calls. `import Zapiack` brings it in with push; or link `ZapiackRealtime` alone.

Your app never holds an API key. Your **server** asks Zapiack for a short-lived token for the signed-in user (the key needs the **Realtime** scope, or no scope limits), and hands it to the app:

```bash
curl -X POST https://api.zapiack.com/v1/realtime/tokens \
  -H "Authorization: Bearer $ZAPIACK_API_KEY" -H "Content-Type: application/json" \
  -d '{"userId":"user_42","capabilities":{"chat:*":["subscribe","publish","presence"]}}'
# → { "token": "eyJ…", "expiresAt": "…", "url": "wss://rt.zapiack.com/?token=eyJ…" }
```

`capabilities` says what that user may do on which channels (`*` matches anything): `subscribe`, `publish`, `presence`, `history`, `signal`. Tokens last an hour unless you ask for less (`ttlSeconds`, at most a day).

In the app:

```swift
import Zapiack

let realtime = ZapiackRealtime(getToken: {
    // Ask YOUR server for a token. Called on every connect, so an expired token is replaced.
    let (data, _) = try await URLSession.shared.data(from: URL(string: "https://your.server/realtime-token")!)
    return String(decoding: data, as: UTF8.self)
})
try await realtime.connect()

let sub = await realtime.subscribe("chat:room-1") { message in print(message.from ?? "-", message.data) }
let result = try await realtime.publish("chat:room-1", data: .object(["text": .string("hi")]), persist: true) // returns when the server confirms

await realtime.enterPresence("chat:room-1", data: .object(["name": .string("Ann")]))
await realtime.signal("call-7", to: otherConnectionId, event: "offer", data: .object(["sdp": .string(sdp)]))
await realtime.setOnError { print($0.code, $0.message) }
sub.cancel()
```

Handlers are called off the main thread: hop to `MainActor` before touching views.

- **Reconnects by itself** with a growing, jittered pause, fetches a fresh token each time, re-joins every channel and replays what it missed since the last message it saw (publish with `persist` to make a message replayable). Messages already seen are not repeated.
- **Sends made while offline** wait (up to 100) and go out in order once the line is back.
- A message that cannot be replayed because the client was away longer than the project's retention is reported as an error with code 410: reload that channel's history over REST.
- The project can refuse a client for good (Realtime switched off, or the connection was removed in the dashboard). Then `connect` fails with code 403 and it does not retry.

## Voice and video calls

> **Pilot beta.** Voice & Video is in pilot beta, so your account needs access first: request it in the Zapiack dashboard under **Voice & Video**. Until you are approved, creating a room, starting a call or minting a token fails with HTTP 403 and the error code `calls_pilot_access_required`.

One-to-one and group calls: microphone, camera (front and back), mute, speaker, and recovery when the phone changes network. The call protocol client is written for this SDK, so there is no mediasoup library behind it; the engine is Google's libwebrtc, brought in as a Swift package (`stasel/WebRTC`) and included in the `Zapiack` product.

Add `NSCameraUsageDescription` and `NSMicrophoneUsageDescription` to your `Info.plist`. Your server makes the room and a token for each person (`POST /v1/calls/rooms` and `POST /v1/calls/tokens`, or `POST /v1/calls` to ring someone) and gives the token to the app. The app never holds your API key.

```swift
import Zapiack
import WebRTC

let call = ZapiackCalls.makeCall { try await myServer.callToken() }   // called on every connect

await call.onTrack { remote in
    // Video: give the engine's track to a renderer. Audio plays by itself.
    if let video = ZapiackCalls.videoTrack(remote.track) { video.add(renderer) }
}
await call.onTrackEnded { remove($0.identity, $0.source) }
await call.onEnded { reason in dismiss() }

try await call.join()
try await call.enableMicrophone()
try await call.enableCamera()      // the front camera
await call.setSpeaker(true)
try await call.switchCamera()      // front <-> back
try await call.setMuted(.audio, true)
await call.leave()
```

What a person may send comes from their token: a `listener` can receive but never send. `ZapiackCall` is an actor, so call it with `await`; its callbacks arrive off the main thread.

To send pictures that do not come from a camera (a filter, an overlay), make a track you feed yourself with `ZapiackCalls.makeVideoTrack()` and give it to `enableCamera(_:)`.

On a phone the network changes under a call. The client gives a path that goes `disconnected` a few seconds to recover, then restarts it with fresh parameters from the server. If the connection to the server itself dropped, it rejoins the room and picks up who is there now.

**Keeping a call alive in the background.** Add the `audio` background mode to your target (Signing & Capabilities, Background Modes, "Audio, AirPlay, and Picture in Picture"; `UIBackgroundModes` = `audio`). The client sets the audio session to `playAndRecord` with the `voiceChat` mode when the microphone is turned on, and iOS then keeps the app running while the call's audio is going. A call does not need to be restarted if the network changes or an event is missed: the client re-asks the server who is in the room every 30 seconds.

**Not covered yet:** the system's own call screen (CallKit with PushKit, so a call rings on a locked phone and shows in the Phone app), which needs the `voip` background mode, a VoIP push certificate and your app's own CallKit provider; and screen sharing, which on iOS needs a ReplayKit broadcast extension: make its track yourself and pass it as `screenTrack` to `makeCall`. Ringing a phone that is closed is done with push: see `POST /v1/calls`.

**Tested** on the iOS Simulator against the real gateway and media server with a Chrome on the other side (`CallE2eTests`, run by `media.native.spec.ts` in the backend), and in plain Swift against the real mediasoup-client's output. Not run on a physical iPhone.

## Tests

```
swift test
```

## Licence of the call code

MIT, including code derived from mediasoup-client (ISC) and sdp-transform (MIT): see `NOTICE`.
