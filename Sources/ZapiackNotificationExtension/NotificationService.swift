import Foundation
import UserNotifications
import ZapiackCore

/// Subclass this as the principal class of a Notification Service Extension. It reports that a push arrived, shows its picture
/// and sets up its buttons, then hands the notification to the system.
///
///     class NotificationService: ZapiackNotificationService {
///         override var appGroup: String { "group.com.example.app" }
///     }
open class ZapiackNotificationService: UNNotificationServiceExtension {
    /// The App Group shared with the main app.
    open var appGroup: String { "" }

    private var contentHandler: ((UNNotificationContent) -> Void)?
    private var best: UNMutableNotificationContent?
    private var finished = false
    private let lock = NSLock()

    override open func didReceive(_ request: UNNotificationRequest, withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void) {
        self.contentHandler = contentHandler
        let content = (request.content.mutableCopy() as? UNMutableNotificationContent) ?? UNMutableNotificationContent()
        best = content

        guard let block = PushBlock(userInfo: request.content.userInfo) else {
            finish(content)
            return
        }

        Task {
            self.registerButtons(for: block, on: content)

            async let receipt: Void = self.report(block)
            async let picture: UNNotificationAttachment? = self.attachment(for: block)
            if let attachment = await picture { content.attachments = [attachment] }
            await receipt
            self.finish(content)
        }
    }

    override open func serviceExtensionTimeWillExpire() {
        // Out of time: show what there is, without waiting for the picture or the receipt.
        if let best { finish(best) }
    }

    private func finish(_ content: UNNotificationContent) {
        lock.lock()
        defer { lock.unlock() }
        guard !finished else { return }
        finished = true
        contentHandler?(content)
    }

    private func report(_ block: PushBlock) async {
        guard let storage = SharedDefaultsStorage(appGroup: appGroup), let config = SharedState.load(from: storage),
              let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup) else { return }
        let queue = EventQueue(directory: container.appendingPathComponent("zapiack-events", isDirectory: true))
        // Written first, so the receipt survives even if the send below does not finish in time and the app sends it later.
        queue.add(Processing.receivedEvent(for: block))
        await queue.flush(using: SdkApi(config: config))
    }

    private func attachment(for block: PushBlock) async -> UNNotificationAttachment? {
        guard let url = Processing.imageURL(from: block) else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        guard let (temp, response) = await download(request),
              let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { return nil }
        let type = ImageFile.kind(mimeType: response.mimeType, url: url)
        guard let type else { return nil }
        let target = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension(type.fileExtension)
        do {
            try FileManager.default.moveItem(at: temp, to: target)
            return try UNNotificationAttachment(identifier: "zapiack-image", url: target, options: nil)
        } catch {
            return nil
        }
    }

    /// `URLSession.download(for:)` needs iOS 15; this works from iOS 13.
    private func download(_ request: URLRequest) async -> (URL, URLResponse)? {
        await withCheckedContinuation { continuation in
            URLSession.shared.downloadTask(with: request) { url, response, error in
                guard let url, let response, error == nil else { return continuation.resume(returning: nil) }
                // The system removes the file when this block returns, so it is moved to somewhere of ours first.
                let kept = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                do {
                    try FileManager.default.moveItem(at: url, to: kept)
                    continuation.resume(returning: (kept, response))
                } catch {
                    continuation.resume(returning: nil)
                }
            }.resume()
        }
    }

    /// Buttons differ by message, so each message gets a category of its own, added to the ones the app already has. A grid
    /// layout keeps the fixed `zapiack-layout` category instead: that is how iOS finds the content extension that draws it, and the
    /// extension sets the buttons itself.
    private func registerButtons(for block: PushBlock, on content: UNMutableNotificationContent) {
        if content.userInfo["zp_layout"] is String {
            let layout = UNNotificationCategory(identifier: "zapiack-layout", actions: [], intentIdentifiers: [], options: [])
            UNUserNotificationCenter.current().getNotificationCategories { existing in
                if !existing.contains(where: { $0.identifier == "zapiack-layout" }) { UNUserNotificationCenter.current().setNotificationCategories(existing.union([layout])) }
            }
            content.categoryIdentifier = "zapiack-layout"
            return
        }
        guard let actions = block.a, !actions.isEmpty else { return }
        let identifier = "zapiack-\(block.d)"
        let category = UNNotificationCategory(
            identifier: identifier,
            actions: actions.prefix(6).map { UNNotificationAction(identifier: $0.id, title: $0.title, options: [.foreground]) },
            intentIdentifiers: [],
            options: []
        )
        UNUserNotificationCenter.current().getNotificationCategories { existing in
            let kept = existing.filter { !$0.identifier.hasPrefix("zapiack-") || $0.identifier == "zapiack-actions" || $0.identifier == "zapiack-layout" }
            UNUserNotificationCenter.current().setNotificationCategories(kept.union([category]))
        }
        content.categoryIdentifier = identifier
    }
}
