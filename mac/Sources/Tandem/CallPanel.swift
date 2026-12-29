import AppKit
import SwiftUI

/// Incoming and current call, floating in the corner above everything.
final class CallPanel: NSPanel {
    let phone: Phone
    private var ring: NSSound?

    init(_ p: Phone, _ app: AppModel) {
        phone = p
        super.init(contentRect: NSRect(x: 0, y: 0, width: 340, height: 132), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        level = .statusBar; isOpaque = false; backgroundColor = .clear; hasShadow = true; isMovableByWindowBackground = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]; hidesOnDeactivate = false; isReleasedWhenClosed = false
        contentView = NSHostingView(rootView: CallView(phone: p, app: app, audio: app.audio))
    }
    func present(ringing: Bool) {
        if !isVisible, let a = NSScreen.main?.visibleFrame { setFrameOrigin(NSPoint(x: a.maxX - 356, y: a.maxY - 148)) }
        orderFrontRegardless()
        if ringing, ring == nil, Settings.d.object(forKey: "ringMac") as? Bool ?? true { ring = NSSound(named: "Submarine"); ring?.loops = true; ring?.play() }
        if !ringing { ring?.stop(); ring = nil }
    }
    func finish() { ring?.stop(); ring = nil; close() }
}

struct CallView: View {
    @ObservedObject var phone: Phone
    let app: AppModel
    @ObservedObject var audio: HandsFree
    @State private var muted = false

    var body: some View {
        if let c = phone.call {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 12) {
                    Text(c.name.isEmpty ? "#" : String(c.name.prefix(1))).font(.title2.weight(.semibold)).foregroundStyle(.white)
                        .frame(width: 42, height: 42).background(Color.brand, in: Circle())
                    VStack(alignment: .leading, spacing: 2) {
                        Text(c.title).font(.headline).lineLimit(1)
                        if c.state == "ringing" { Text("Calling \(phone.name)").foregroundStyle(.secondary).lineLimit(1) }
                        else {
                            HStack(spacing: 5) {
                                Text(c.since, style: .timer).monospacedDigit()
                                Text(["talking": "on this Mac", "connecting": "moving to this Mac…", "failed": "on the phone, Bluetooth didn't connect"][audio.state] ?? "on the phone").lineLimit(1)
                            }.foregroundStyle(.secondary)
                        }
                    }
                    Spacer(minLength: 0)
                }
                HStack(spacing: 8) {
                    if c.state == "ringing" {
                        action("Decline", "phone.down.fill", .red) { phone.send("hangup") }
                        action(audio.isSet ? "Answer" : "Answer on phone", "phone.fill", .green) { app.answer(phone) }
                    } else {
                        if audio.state == "talking" {
                            action(muted ? "Unmute" : "Mute", muted ? "mic.slash.fill" : "mic.fill", .gray) { muted.toggle(); audio.mute(muted) }
                            action("To phone", "iphone", .gray) { audio.talkOnPhone() }
                        } else if audio.isSet { action(audio.state == "connecting" ? "Connecting" : "Talk here", "laptopcomputer", .gray) { audio.talkHere() } }
                        action("End", "phone.down.fill", .red) { phone.send("hangup") }
                    }
                }
            }
            .padding(16).frame(width: 340, height: 132).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        }
    }
    private func action(_ t: String, _ icon: String, _ c: Color, _ f: @escaping () -> Void) -> some View {
        Button(action: f) { Label(t, systemImage: icon).font(.callout.weight(.semibold)).lineLimit(1).frame(maxWidth: .infinity).frame(height: 34) }
            .buttonStyle(.plain).foregroundStyle(.white).background(c, in: Capsule()).contentShape(Capsule())
    }
}
