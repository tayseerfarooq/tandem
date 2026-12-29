import AppKit
import Combine
import SwiftUI

/// The phone as an object on the desktop: just the screen, with a bar that appears when you point at it.
final class MirrorWindow: NSWindow, NSWindowDelegate {
    static let bar: CGFloat = 40, bezel: CGFloat = 7
    private let phone: Phone
    private let root: MirrorView
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    init(_ p: Phone) {
        phone = p; root = MirrorView(p)
        super.init(contentRect: NSRect(x: 0, y: 0, width: 360, height: 800), styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        title = p.name; titleVisibility = .hidden; titlebarAppearsTransparent = true
        isOpaque = false; backgroundColor = .clear; hasShadow = true; isReleasedWhenClosed = false
        isMovableByWindowBackground = false; delegate = self
        contentView = root
        fit(); center(); makeFirstResponder(root)
        root.showBar(true)
    }

    private var aspect: CGFloat { phone.video.width / max(phone.video.height, 1) }
    private func size(height: CGFloat) -> NSSize {
        let v = height - Self.bar - 2 * Self.bezel
        return NSSize(width: (v * aspect + 2 * Self.bezel).rounded(), height: height.rounded())
    }

    /// Called when the phone rotates or first reports its size.
    func fit() {
        let area = (screen ?? NSScreen.main)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1400, height: 900)
        var h = aspect < 1 ? min(area.height * 0.86, 880) : min(area.height * 0.6, 560)
        if size(height: h).width > area.width * 0.9 { h = (area.width * 0.9 - 2 * Self.bezel) / aspect + Self.bar + 2 * Self.bezel }
        let s = size(height: h)
        guard abs(s.width - frame.width) > 2 || abs(s.height - frame.height) > 2 else { return }
        var f = NSRect(x: frame.midX - s.width / 2, y: frame.maxY - s.height, width: s.width, height: s.height)
        f.origin.x = min(max(f.minX, area.minX), area.maxX - f.width); f.origin.y = min(max(f.minY, area.minY), area.maxY - f.height)
        setFrame(f, display: true, animate: isVisible); invalidateShadow()
    }
    func windowWillResize(_ w: NSWindow, to s: NSSize) -> NSSize {
        // Follow whichever edge moved more.
        let byW = (s.width - 2 * Self.bezel) / aspect + Self.bar + 2 * Self.bezel
        return size(height: max(aspect < 1 ? 420 : 260, abs(s.width - frame.width) > abs(s.height - frame.height) ? byW : s.height))
    }
    func windowDidResize(_ n: Notification) { invalidateShadow() }
    func windowWillClose(_ n: Notification) { phone.app.mirrorClosed(phone) }
}

final class MirrorView: NSView {
    private let phone: Phone
    private let bar = NSVisualEffectView(), shell = NSView(), screen = NSView()
    private var overlay: NSView!
    private var subs = Set<AnyCancellable>()
    private var hide: DispatchWorkItem?

    override var acceptsFirstResponder: Bool { true }
    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for e: NSEvent?) -> Bool { true }

    init(_ p: Phone) {
        phone = p
        super.init(frame: .zero)
        wantsLayer = true
        shell.wantsLayer = true; shell.layer!.backgroundColor = NSColor.black.cgColor; shell.layer!.cornerCurve = .continuous
        shell.layer!.borderColor = NSColor(white: 1, alpha: 0.16).cgColor; shell.layer!.borderWidth = 1
        screen.wantsLayer = true; screen.layer!.masksToBounds = true; screen.layer!.cornerCurve = .continuous
        screen.layer!.addSublayer(p.picture.layer)
        bar.material = .hudWindow; bar.state = .active; bar.wantsLayer = true; bar.layer!.cornerRadius = 14; bar.layer!.cornerCurve = .continuous; bar.layer!.masksToBounds = true
        overlay = NSHostingView(rootView: MirrorOverlay(phone: p))
        let buttons = NSStackView(views: [
            button("chevron.backward", "Back  ⌘[", #selector(back)), button("circle", "Home  ⌘1", #selector(home)), button("square.on.square", "Recent apps  ⌘2", #selector(recents)),
            button("bell", "Notifications  ⌘3", #selector(shade)), button("speaker.wave.2", "Mute phone sound", #selector(mute(_:)))])
        buttons.spacing = 4; buttons.translatesAutoresizingMaskIntoConstraints = false
        bar.addSubview(buttons)
        NSLayoutConstraint.activate([buttons.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -8), buttons.centerYAnchor.constraint(equalTo: bar.centerYAnchor)])
        screen.addSubview(overlay)          // inside, so it gets the rounded corners
        [shell, screen, bar].forEach(addSubview)
        registerForDraggedTypes([.fileURL])
        p.$mirror.combineLatest(p.$locked).sink { [weak self] s, l in self?.overlay.isHidden = s == "on" && !l }.store(in: &subs)
    }
    required init?(coder: NSCoder) { nil }

    private func button(_ symbol: String, _ tip: String, _ a: Selector) -> NSButton {
        let b = NSButton(image: NSImage(systemSymbolName: symbol, accessibilityDescription: tip)!, target: self, action: a)
        b.isBordered = false; b.toolTip = tip; b.contentTintColor = .labelColor; b.refusesFirstResponder = true
        b.widthAnchor.constraint(equalToConstant: 26).isActive = true; b.heightAnchor.constraint(equalToConstant: 26).isActive = true
        return b
    }

    override func layout() {
        super.layout()
        let top = MirrorWindow.bar, bz = MirrorWindow.bezel
        bar.frame = NSRect(x: 0, y: 0, width: bounds.width, height: top - 6)
        shell.frame = NSRect(x: 0, y: top, width: bounds.width, height: bounds.height - top)
        screen.frame = shell.frame.insetBy(dx: bz, dy: bz); overlay.frame = screen.bounds
        let r = min(bounds.width, bounds.height) * 0.11
        shell.layer!.cornerRadius = r; screen.layer!.cornerRadius = r - bz
        CATransaction.begin(); CATransaction.setDisableActions(true); phone.picture.layer.frame = screen.bounds; CATransaction.commit()
        for (i, t) in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton].enumerated() {
            if let b = window?.standardWindowButton(t), let s = b.superview { b.setFrameOrigin(NSPoint(x: 12 + CGFloat(i) * 20, y: s.bounds.height - (top - 6) / 2 - b.frame.height / 2)) }
        }
    }

    // MARK: the bar

    override func updateTrackingAreas() {
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect], owner: self))
    }
    override func mouseEntered(with e: NSEvent) { showBar(true) }
    override func mouseMoved(with e: NSEvent) { if convert(e.locationInWindow, from: nil).y < 90 { showBar(true) } }
    override func mouseExited(with e: NSEvent) { showBar(false) }

    func showBar(_ on: Bool) {
        hide?.cancel()
        func set(_ a: CGFloat) {
            NSAnimationContext.runAnimationGroup { c in
                c.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.18
                bar.animator().alphaValue = a
                for t in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] { window?.standardWindowButton(t)?.animator().alphaValue = a }
            } completionHandler: { [weak self] in self?.window?.invalidateShadow() }
        }
        if on { set(1) } else { let w = DispatchWorkItem { set(0) }; hide = w; DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: w) }
    }

    private func key(_ k: String) { needControl(); phone.send("key", ["k": k]) }
    @objc func back() { key("back") }
    @objc func home() { key("home") }
    @objc func recents() { key("recents") }
    @objc func shade() { key("shade") }
    @objc func mute(_ b: NSButton) { phone.sound.muted.toggle(); b.image = NSImage(systemSymbolName: phone.sound.muted ? "speaker.slash" : "speaker.wave.2", accessibilityDescription: "Sound") }

    private var warned = false
    private func needControl() {
        guard !phone.canControl, !warned, let window else { return }
        warned = true
        let a = NSAlert(); a.messageText = "You can see the phone but not control it yet"
        a.informativeText = "On the phone, open Tandem, choose Mouse and keyboard, and turn on Tandem in Accessibility."
        a.beginSheetModal(for: window)
    }

    // MARK: pointer

    private var down = false
    private func touch(_ a: Int, _ p: NSPoint) {
        let v = CGPoint(x: (p.x - screen.frame.minX) / screen.frame.width, y: (p.y - screen.frame.minY) / screen.frame.height)
        phone.send("touch", ["a": a, "x": min(max(v.x, 0), 1), "y": min(max(v.y, 0), 1)])
    }
    override func mouseDown(with e: NSEvent) {
        window?.makeFirstResponder(self)
        let p = convert(e.locationInWindow, from: nil)
        guard phone.mirror == "on", screen.frame.contains(p) else { if p.y < MirrorWindow.bar { window?.performDrag(with: e) }; return }
        needControl(); endScroll(); down = true; touch(0, p)
    }
    override func mouseDragged(with e: NSEvent) { if down { touch(1, convert(e.locationInWindow, from: nil)) } }
    override func mouseUp(with e: NSEvent) { if down { down = false; touch(2, convert(e.locationInWindow, from: nil)) } }
    override func rightMouseDown(with e: NSEvent) { back() }

    // Trackpad scrolling becomes a finger that follows the content.
    private var finger: NSPoint?
    private var stop: DispatchWorkItem?
    override func scrollWheel(with e: NSEvent) {
        guard phone.mirror == "on", !down, e.momentumPhase == [] else { return }      // the phone adds its own fling
        if e.phase == .ended || e.phase == .cancelled { return endScroll() }
        let k: CGFloat = e.hasPreciseScrollingDeltas ? 1 : 14
        let dx = e.scrollingDeltaX * k, dy = e.scrollingDeltaY * k
        guard dx != 0 || dy != 0 else { return }
        let area = screen.frame.insetBy(dx: 12, dy: 30)
        var p = finger ?? convert(e.locationInWindow, from: nil)
        if finger == nil || !area.contains(NSPoint(x: p.x + dx, y: p.y + dy)) {
            endScroll()
            p = NSPoint(x: min(max(p.x, area.minX), area.maxX), y: min(max(p.y, area.minY), area.maxY))
            if !area.contains(NSPoint(x: p.x + dx, y: p.y + dy)) { p = NSPoint(x: area.midX, y: area.midY) }     // ran off the edge: start again from the middle
            touch(0, p)
        }
        p.x += dx; p.y += dy; finger = p; touch(1, p)
        stop?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.endScroll() }
        stop = w; DispatchQueue.main.asyncAfter(deadline: .now() + (e.phase == [] ? 0.12 : 1), execute: w)
    }
    private func endScroll() { stop?.cancel(); if let f = finger { finger = nil; touch(2, f) } }

    // MARK: keyboard

    override func performKeyEquivalent(with e: NSEvent) -> Bool {
        guard e.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command, window?.isKeyWindow == true else { return super.performKeyEquivalent(with: e) }
        switch e.charactersIgnoringModifiers {
        case "[": back(); case "1": home(); case "2": recents(); case "3": shade()
        case "v": paste(nil)
        default: return super.performKeyEquivalent(with: e)
        }
        return true
    }
    @objc func paste(_ s: Any?) { if let t = NSPasteboard.general.string(forType: .string) { needControl(); phone.send("text", ["s": t]) } }
    override func keyDown(with e: NSEvent) { guard phone.mirror == "on" else { return }; needControl(); interpretKeyEvents([e]) }
    override func insertText(_ s: Any) { if let t = s as? String { phone.send("text", ["s": t]) } }
    override func doCommand(by s: Selector) {
        switch s {
        case #selector(insertNewline(_:)): key("enter")
        case #selector(deleteBackward(_:)): key("delete")
        case #selector(deleteForward(_:)): key("fdelete")
        case #selector(moveLeft(_:)): key("left"); case #selector(moveRight(_:)): key("right")
        case #selector(moveUp(_:)): key("up"); case #selector(moveDown(_:)): key("down")
        case #selector(insertTab(_:)): key("tab"); case #selector(cancelOperation(_:)): key("back")
        default: break
        }
    }

    // MARK: drop files on the phone

    override func draggingEntered(_ s: NSDraggingInfo) -> NSDragOperation { .copy }
    override func performDragOperation(_ s: NSDraggingInfo) -> Bool {
        guard let u = s.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] else { return false }
        phone.sendFiles(u); return true
    }
}

struct MirrorOverlay: View {
    @ObservedObject var phone: Phone
    @State private var pin = ""
    @FocusState private var typing: Bool
    /// Android blacks out its own PIN screen when it is being shared, so the PIN is typed here instead.
    @ViewBuilder private var unlock: some View {
        Image(systemName: "lock.fill").font(.system(size: 30, weight: .light))
        Text("Phone is locked").font(.title3.weight(.semibold))
        SecureField("PIN or password", text: $pin).textFieldStyle(.roundedBorder).multilineTextAlignment(.center).frame(maxWidth: 200).focused($typing).onSubmit(go).onAppear { typing = true }
        Button(phone.unlocking ? "Unlocking…" : "Unlock", action: go).disabled(pin.isEmpty || phone.unlocking)
        if let e = phone.unlockProblem { Text(e).font(.callout).multilineTextAlignment(.center).foregroundStyle(.orange) }
    }
    private func go() { guard !pin.isEmpty, !phone.unlocking else { return }; phone.unlock(pin); pin = "" }
    var body: some View {
        VStack(spacing: 14) {
            if phone.locked { unlock } else {
            Image(systemName: "iphone.gen2.radiowaves.left.and.right").font(.system(size: 34, weight: .light))
            Text("Look at your phone").font(.title3.weight(.semibold))
            Text("Tap Start on the screen-sharing question.").multilineTextAlignment(.center).foregroundStyle(.secondary)
            ProgressView().controlSize(.small).padding(.top, 6)
            }
        }.padding(28).frame(maxWidth: .infinity, maxHeight: .infinity).background(.black).environment(\.colorScheme, .dark)
    }
}
