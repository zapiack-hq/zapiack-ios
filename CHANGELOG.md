# Changelog

All notable changes to Zapiack for iOS are listed here. Versions follow [semantic versioning](https://semver.org).

## 0.2.1

- The expanded layout grows with the person's text size instead of cutting off its lower rows.

## 0.2.0

- Laid-out designs: extra lines of writing, text size, colour, weight and alignment, circular and square pictures, up to six buttons with icons.

## 0.1.0

First release.

Push for iOS apps: registers the device, shows pictures and buttons through a notification service extension, reports arrivals and taps.

Also:

- Voice & Video is in pilot beta. An account needs access before it can create a room, start a call or mint a call token; until then those requests fail with HTTP 403 and the error code `calls_pilot_access_required`. Request access in the Zapiack dashboard under Voice & Video.
- Calls: `ZapiackCalls.makeCall` and `ZapiackCall`, voice and video for one-to-one and group calls: microphone, camera (front and back), mute, speaker, and recovery when the phone changes network. The call protocol client is Zapiack's own (`ZapiackCalls`); the engine is Google's libwebrtc through the `stasel/WebRTC` package, now a dependency. Included in `Zapiack`.
- Realtime: `ZapiackRealtime.request` asks a Zapiack service something over the connection, `RealtimeError.reason` carries the service's word for a refusal, and `addStateListener` adds a listener without taking `setOnState`.
- Realtime: `ZapiackRealtime` for live messages over one WebSocket: channels, presence, signals, resume after a dropped connection. Included in `Zapiack`.
- Designed layouts: `ZapiackNotificationContent` draws a template's grid layout on long-press; Live Activities draw it too (`ZapiackLayout`).
- Live Activities: template pushes with a timer or progress start a Zapiack Live Activity on iOS 17.2+ (`ZapiackLiveActivity`, `enableLiveActivities()`).
