import AppKit
import UserNotifications

/// Phone notifications in Notification Center, with replies.
final class Alerts: NSObject, UNUserNotificationCenterDelegate {
    static let shared = Alerts()
    weak var app: AppModel?
    private let c = UNUserNotificationCenter.current()

    func start(_ a: AppModel) {
        app = a; c.delegate = self
        let reply = UNTextInputNotificationAction(identifier: "reply", title: "Reply", options: [], textInputButtonTitle: "Send", textInputPlaceholder: "Message")
        let copy = UNNotificationAction(identifier: "copy", title: "Copy Code", options: [])
        c.setNotificationCategories([UNNotificationCategory(identifier: "code", actions: [copy], intentIdentifiers: [], options: []),
                                     UNNotificationCategory(identifier: "reply", actions: [reply], intentIdentifiers: [], options: .customDismissAction),
                                     UNNotificationCategory(identifier: "plain", actions: [], intentIdentifiers: [], options: .customDismissAction)])
        c.requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    private func id(_ key: String, _ p: Phone) -> String { p.id + "|" + key }

    func show(_ n: Note, from p: Phone) {
        guard Settings.d.object(forKey: "banners") as? Bool ?? true else { return }
        if let k = p.code, k.fresh, n.text.filter(\.isNumber).contains(k.code) { return }      // already shown as a code
        let m = UNMutableNotificationContent()
        m.title = n.title.isEmpty ? n.app : n.title
        if !n.title.isEmpty { m.subtitle = n.app }
        m.body = n.text; m.sound = .default; m.categoryIdentifier = n.canReply ? "reply" : "plain"; m.threadIdentifier = p.id + n.app
        m.userInfo = ["phone": p.id, "key": n.id]
        if let t = n.icon?.tiffRepresentation, let png = NSBitmapImageRep(data: t)?.representation(using: .png, properties: [:]) {
            let u = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
            if (try? png.write(to: u)) != nil, let a = try? UNNotificationAttachment(identifier: "icon", url: u) { m.attachments = [a] }
        }
        c.add(UNNotificationRequest(identifier: id(n.id, p), content: m, trigger: nil))
    }
    /// Replaces the ordinary banner for the same text.
    func show(_ k: Code, from p: Phone) {
        for n in p.notes where n.text.filter(\.isNumber).contains(k.code) { remove(n.id, from: p) }
        let m = UNMutableNotificationContent()
        m.title = "Code \(k.code)"; m.body = "From \(k.from). Click to copy."; m.sound = .default; m.categoryIdentifier = "code"; m.interruptionLevel = .timeSensitive
        m.userInfo = ["code": k.code]
        c.add(UNNotificationRequest(identifier: id("code", p), content: m, trigger: nil))
    }
    /// Marked so clipboard history apps don't keep it, and so Tandem doesn't send it back to the phone.
    static func copy(code: String) {
        let pb = NSPasteboard.general; pb.clearContents()
        pb.setString(code, forType: .string); pb.setString("", forType: .init("org.nspasteboard.ConcealedType"))
    }
    func remove(_ key: String, from p: Phone) { c.removeDeliveredNotifications(withIdentifiers: [id(key, p)]) }
    func info(_ title: String, _ body: String) {
        let m = UNMutableNotificationContent(); m.title = title; m.body = String(body.prefix(200))
        c.add(UNNotificationRequest(identifier: UUID().uuidString, content: m, trigger: nil))
    }

    func userNotificationCenter(_ c: UNUserNotificationCenter, willPresent n: UNNotification) async -> UNNotificationPresentationOptions { [.banner, .list, .sound] }
    func userNotificationCenter(_ c: UNUserNotificationCenter, didReceive r: UNNotificationResponse) async {
        let u = r.notification.request.content.userInfo
        if let code = u["code"] as? String {
            if r.actionIdentifier != UNNotificationDismissActionIdentifier { await MainActor.run { Self.copy(code: code) } }
            return
        }
        guard let pid = u["phone"] as? String, let key = u["key"] as? String else { return }
        let text = (r as? UNTextInputNotificationResponse)?.userText, action = r.actionIdentifier
        await MainActor.run {
            guard let p = app?.phones.first(where: { $0.id == pid }) else { return }
            if let text, !text.isEmpty { p.send("notifReply", ["key": key, "text": text]) }
            else if action == UNNotificationDismissActionIdentifier { p.send("notifDismiss", ["key": key]) }
            else if action == UNNotificationDefaultActionIdentifier { app?.select(p); app?.showMain() }
        }
    }
}
