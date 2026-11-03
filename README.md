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

## Users, tags and goals

```swift
ZapiackPush.shared.login("user_123")
ZapiackPush.shared.logout()
ZapiackPush.shared.addTags(["plan": .string("pro")])

ZapiackPush.shared.screen("OrderDetails")          // credited to the push the user tapped
ZapiackPush.shared.track("purchase", properties: ["total": .number(49)])
```

Screens and goals are credited to a push only for a short window after it is tapped.

## Tests

```
swift test
```
