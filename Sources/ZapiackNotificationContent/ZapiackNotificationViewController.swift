#if canImport(UserNotificationsUI) && os(iOS)
import SwiftUI
import UIKit
import UserNotifications
import UserNotificationsUI
import ZapiackLayout

/// Draws a Zapiack template's own layout when someone presses and holds the notification. Subclass it as the principal class of
/// a Notification Content Extension whose Info.plist lists the category `zapiack-layout`:
///
///     class NotificationViewController: ZapiackNotificationViewController {}
///
/// The buttons are given to iOS, which shows them as its own list under the layout; tapping one reaches the app exactly as any
/// Zapiack button does (`ZapiackPush.shared.handle(response)`).
@available(iOS 16.0, *)
open class ZapiackNotificationViewController: UIViewController, UNNotificationContentExtension {
    private var host: UIHostingController<AnyView>?
    private var tree: ZapiackLayoutNode?
    private var model: ZapiackLayoutContent?

    open func didReceive(_ notification: UNNotification) {
        let content = notification.request.content
        let info = content.userInfo
        guard let tree = ZapiackLayoutNode.parse(info["zp_layout"] as? String) else { return }
        let block = info["zapiack"] as? [String: Any]
        let style = block?["s"] as? [String: Any]
        let actions: [(id: String, title: String, icon: String?)] = (block?["a"] as? [[String: Any]] ?? []).compactMap { a in
            guard let id = a["id"] as? String, let title = a["title"] as? String else { return nil }
            return (id, title, (a["s"] as? [String: Any])?["i"] as? String)
        }
        extensionContext?.notificationActions = actions.prefix(6).map { action in
            let icon = action.icon.flatMap(ZapiackLook.symbol(for:)).map { UNNotificationActionIcon(systemImageName: $0) }
            return UNNotificationAction(identifier: action.id, title: action.title, options: [.foreground], icon: icon)
        }

        self.tree = tree
        model = ZapiackLayoutContent(
            title: content.title,
            body: content.body,
            live: ZapiackLiveItem.parse(info["zp_live"] as? String),
            actions: actions.map { $0.title },
            background: style?["c"] as? String,
            received: notification.date,
            hideActions: true
        )
        model?.texts = ZapiackLook.texts(info["zp_text"] as? String)
        model?.looks = ZapiackLook.parse(info["zp_look"] as? String)
        render()

        // The pictures come after the layout: it shows at once and they fill in.
        let thumbnail = (style?["t"] as? String).flatMap(URL.init(string:))
        let picture = (block?["i"] as? String).flatMap(URL.init(string:))
        Task { [weak self] in
            async let t = Self.image(thumbnail)
            async let p = Self.image(picture)
            let (thumb, pic) = await (t, p)
            await MainActor.run {
                self?.model?.thumbnail = thumb
                self?.model?.picture = pic
                self?.render()
            }
        }
    }

    private func render() {
        guard let tree, let model else { return }
        let background = model.background.flatMap(Color.init(zapiackHex:)) ?? Color(red: 0.16, green: 0.16, blue: 0.18)
        let view = AnyView(ZapiackLayoutView(node: tree, content: model).padding(12).background(background))
        if let host {
            host.rootView = view
        } else {
            let h = UIHostingController(rootView: view)
            addChild(h)
            h.view.translatesAutoresizingMaskIntoConstraints = false
            self.view.addSubview(h.view)
            NSLayoutConstraint.activate([
                h.view.leadingAnchor.constraint(equalTo: self.view.leadingAnchor),
                h.view.trailingAnchor.constraint(equalTo: self.view.trailingAnchor),
                h.view.topAnchor.constraint(equalTo: self.view.topAnchor),
                h.view.bottomAnchor.constraint(equalTo: self.view.bottomAnchor),
            ])
            h.didMove(toParent: self)
            host = h
        }
        let width = self.view.bounds.width > 0 ? self.view.bounds.width : UIScreen.main.bounds.width
        // People who read with larger text need a taller card, or the lower rows would be cut off.
        let textScale = max(1, UIFontMetrics.default.scaledValue(for: 17) / 17)
        preferredContentSize = CGSize(width: width, height: CGFloat(tree.rows) * ZapiackLayoutNode.rowPoints * textScale + 24)
    }

    /// Only a secure address is fetched, and only once: a redirect elsewhere is not followed.
    private static func image(_ url: URL?) async -> UIImage? {
        guard let url, url.scheme == "https" else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 10
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { return nil }
        return UIImage(data: data)
    }
}
#endif
