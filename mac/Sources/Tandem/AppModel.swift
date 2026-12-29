import AVFoundation
import AppKit
import Network
import SwiftUI

struct Found: Identifiable { let id: String; let name, model: String; let endpoint: NWEndpoint }

final class AppModel: ObservableObject {
    static let shared = AppModel()
    @Published var phones: [Phone] = []
    @Published var selectedID: String?
    @Published var found: [Found] = []
    @Published var pairing: Pairing?
    @Published var networkDenied = false
    @Published var dialText = ""
    @Published var tab = 0
    let audio = HandsFree()
    let bluetooth = BluetoothSetup()
    var lastPaste = NSPasteboard.general.changeCount
    var openMain: () -> Void = {}
    private var browser: NWBrowser?
    private var timer: Timer?
    private var windows: [String: MirrorWindow] = [:]
    private var callPanel: CallPanel?
    private var awake: NSObjectProtocol?

    struct Pairing { var name: String; var code: String?; var confirmed = false; var error: String?; var link: Link? }
    var selected: Phone? { phones.first { $0.id == selectedID } ?? phones.first }

    func start() {
        for (id, name) in Settings.d.dictionary(forKey: "phones") as? [String: String] ?? [:] { phones.append(Phone(id: id, name: name, app: self)) }
        phones.sort { $0.name < $1.name }
        Alerts.shared.start(self)
        // App Nap would delay calls and drop the link whenever our window is covered.
        awake = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "Connected to phone")
        browse()
        #if TANDEM_TEST
        TestDriver.start(self)
        #endif
        var tick = 0
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            tick += 1; self?.syncClipboard(); if tick % 4 == 0 { self?.reconnect() }
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.phones.forEach { $0.link?.close() }; self?.browse()
        }
        useCallAudio(selected)
    }

    func savePhones() { Settings.d.set(Dictionary(uniqueKeysWithValues: phones.map { ($0.id, $0.name) }), forKey: "phones") }
    func select(_ p: Phone) { selectedID = p.id }
    func message(_ p: Phone, _ number: String, _ name: String) { p.openChat(number: number, name: name); tab = 4 }
    func showMain() { openMain(); NSApp.activate(ignoringOtherApps: true) }

    // MARK: Bonjour

    func browse() {
        browser?.cancel()
        let b = NWBrowser(for: .bonjourWithTXTRecord(type: "_tandem._tcp", domain: nil), using: .tcp)
        b.stateUpdateHandler = { [weak self] s in
            switch s {
            case .ready: self?.networkDenied = false
            case .waiting(let e), .failed(let e): if case .dns(-65570) = e { self?.networkDenied = true }
            default: break
            }
        }
        b.browseResultsChangedHandler = { [weak self] r, _ in
            var seen = Set<String>()
            self?.found = r.compactMap { r in
                guard case let .bonjour(t) = r.metadata, let id = t["id"], seen.insert(id).inserted, case let .service(name, _, _, _) = r.endpoint else { return nil }
                #if TANDEM_TEST
                return nil      // test runs must never touch a real phone
                #endif
                return Found(id: id, name: name, model: t["model"] ?? "", endpoint: r.endpoint)
            }.sorted { $0.name < $1.name }
            self?.reconnect()
        }
        b.start(queue: .main); browser = b
    }

    private func reconnect() {
        for p in phones where p.link == nil && p.trying == nil {
            guard let key = Keychain.load(p.id) else { continue }
            var ends: [NWEndpoint] = found.filter { $0.id == p.id }.map(\.endpoint)
            // Sleeping phones can miss Bonjour queries, so also try where it last was.
            if let a = Settings.d.string(forKey: "addr.\(p.id)")?.components(separatedBy: "|"), a.count == 2, let port = NWEndpoint.Port(a[1]) { ends.append(.hostPort(host: .init(a[0]), port: port)) }
            guard !ends.isEmpty else { continue }
            let e = ends[p.tries % ends.count]; p.tries += 1
            let l = Link(e, .session(phoneID: p.id, key: key))
            p.trying = l                     // keeps the handshake alive
            l.onReady = { l, _ in DispatchQueue.main.async { p.attach(l) } }
            l.onEnd = { why in DispatchQueue.main.async { p.trying = nil; if why?.contains("Pair again") == true { p.problem = why } } }
            l.start()
        }
    }

    // MARK: pairing

    func pair(_ endpoint: NWEndpoint, name: String) {
        pairing?.link?.close()
        let l = Link(endpoint, .pair)
        pairing = Pairing(name: name, link: l)
        l.onCode = { n, c in DispatchQueue.main.async { self.pairing?.name = n; self.pairing?.code = c } }
        l.onReady = { l, key in DispatchQueue.main.async {
            Keychain.save(l.phoneID, key)
            let p = self.phones.first { $0.id == l.phoneID } ?? { let p = Phone(id: l.phoneID, name: l.phoneName, app: self); self.phones.append(p); return p }()
            p.name = l.phoneName; p.link?.close(); p.attach(l)
            self.savePhones(); self.selectedID = p.id; self.pairing = nil
        } }
        l.onEnd = { why in DispatchQueue.main.async { if self.pairing?.link === l { self.pairing?.error = why ?? "Pairing stopped."; self.pairing?.link = nil } } }
        l.start()
    }
    func confirmPairing() { pairing?.confirmed = true; pairing?.link?.confirmCode() }
    func cancelPairing() { let l = pairing?.link; pairing = nil; l?.close() }

    func forget(_ p: Phone) {
        p.send("unpair"); p.link?.close(); Keychain.delete(p.id); Settings.d.removeObject(forKey: "addr.\(p.id)"); Settings.d.removeObject(forKey: "callAudio.\(p.id)"); Settings.d.removeObject(forKey: "btName.\(p.id)")
        phones.removeAll { $0.id == p.id }; savePhones()
    }

    // MARK: mirroring

    func mirror(_ p: Phone) {
        guard p.online else { return }
        let w = windows[p.id] ?? MirrorWindow(p); windows[p.id] = w
        w.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
        guard p.mirror == "off" || p.mirror == "paused" else { return }
        p.problem = nil; p.mirror = "asking"
        p.picture.needsKeyframe = { [weak p] in p?.send("keyframe") }
        p.picture.expectNew()
        p.send("mirrorStart", ["maxSide": Settings.d.object(forKey: "maxSide") as? Int ?? 1920, "bitrate": 12_000_000, "audio": Settings.d.object(forKey: "sound") as? Bool ?? true])
    }
    func mirrorSized(_ p: Phone) { windows[p.id]?.fit() }
    func mirrorEnded(_ p: Phone) { p.sound.stop(); windows.removeValue(forKey: p.id)?.orderOut(nil) }
    func mirrorClosed(_ p: Phone) { p.send(p.mirror == "on" ? "mirrorPause" : "mirrorStop"); p.sound.stop(); p.mirror = p.mirror == "on" ? "paused" : "off"; windows[p.id] = nil }
    #if TANDEM_TEST
    func closeMirrorForTest(_ p: Phone) { windows[p.id]?.close() }
    #endif
    func stopSharing(_ p: Phone) { p.send("mirrorStop"); p.mirror = "off"; mirrorEnded(p) }

    // MARK: calls

    func callChanged(_ p: Phone) {
        if p.call != nil, phones.allSatisfy({ $0 === p || $0.call == nil }) { useCallAudio(p) }
        if p.call != nil {
            if p.call?.state == "active" { audio.callActive() }
            if callPanel?.phone !== p { callPanel?.close(); callPanel = CallPanel(p, self) }
            callPanel?.present(ringing: p.call?.state == "ringing")
        } else { callPanel?.finish(); callPanel = nil; if phones.allSatisfy({ $0.call == nil }) { audio.callEnded() } }
    }
    func answer(_ p: Phone) { p.send("answer"); useCallAudio(p); if audio.isSet { audio.talkHere() } }
    func dial(_ p: Phone, _ number: String) { p.problem = nil; p.send("dial", ["number": number]); useCallAudio(p); if audio.isSet { audio.talkHere()
            DispatchQueue.main.asyncAfter(deadline: .now() + 12) { if self.phones.allSatisfy({ $0.call == nil }) { self.audio.callEnded() } } } }
    /// Talk through the Mac by default once a phone is paired over Bluetooth; "" means the user chose the phone.
    /// Each phone has its own Bluetooth address, so a call never goes to another device.
    private func useCallAudio(_ p: Phone?) {
        guard let p else { return audio.use(nil) }
        let key = "callAudio.\(p.id)", saved = Settings.d.string(forKey: key)
        var a = saved
        if a == nil { let e = HandsFree.entries(for: btName(p)); if e.count == 1 { a = e[0].address; Settings.d.set(a, forKey: key) } }
        guard let a, !a.isEmpty else { return audio.use(nil) }
        audio.use(a); AVCaptureDevice.requestAccess(for: .audio) { _ in }
    }
    func btName(_ p: Phone) -> String { Settings.d.string(forKey: "btName.\(p.id)") ?? p.name }
    func callAudio(_ p: Phone) -> String { Settings.d.string(forKey: "callAudio.\(p.id)") ?? "" }
    func setCallAudio(_ p: Phone, _ address: String) { Settings.d.set(address, forKey: "callAudio.\(p.id)"); useCallAudio(p) }

    // MARK: clipboard

    private func syncClipboard() {
        let pb = NSPasteboard.general
        guard pb.changeCount != lastPaste else { return }
        lastPaste = pb.changeCount
        guard Settings.d.object(forKey: "clipboard") as? Bool ?? true, let p = selected, p.online else { return }
        // Password managers mark what they copy; never pass that on.
        let secret = ["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType", "org.nspasteboard.AutoGeneratedType"]
        guard !(pb.types ?? []).contains(where: { secret.contains($0.rawValue) }), let s = pb.string(forType: .string), !s.isEmpty, s.utf8.count < 200_000 else { return }
        p.send("clip", ["text": s])
    }

    // MARK: links and files from other apps

    func open(_ urls: [URL]) {
        let files = urls.filter(\.isFileURL)
        if !files.isEmpty { tab = 3; selected?.sendFiles(files) }
        if let t = urls.first(where: { $0.scheme == "tel" }) {
            // Fill in the number but let the user press Call: any web page can open a tel: link.
            dialText = (t.absoluteString.dropFirst(4).removingPercentEncoding ?? "").filter { $0.isNumber || "+*#".contains($0) }; tab = 0
        }
        showMain()
    }
}
