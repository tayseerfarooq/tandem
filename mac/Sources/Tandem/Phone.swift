import AppKit
import Network
import SwiftUI

enum Settings {
    static let d = UserDefaults.standard
    static var macID: String = { if let s = d.string(forKey: "macID") { return s }; let s = UUID().uuidString; d.set(s, forKey: "macID"); return s }()
    static var macName: String {
        #if TANDEM_TEST
        return "MacBook Pro"        // keeps the owner's name out of screenshots
        #else
        return Host.current().localizedName ?? "Mac"
        #endif
    }
}

struct Call: Equatable { var state: String, number: String, name: String, incoming: Bool, since: Date
    var title: String { !name.isEmpty ? name : number.isEmpty ? "Unknown number" : number } }
struct Note: Identifiable { let id: String; var app, title, text: String; var time: Date; var icon: NSImage?; var canReply: Bool }
struct LogItem: Identifiable { let id = UUID(); let name, number: String; let type: Int; let date: Date; let secs: Int
    var title: String { !name.isEmpty ? name : number.isEmpty ? "Private number" : number } }
struct Person: Identifiable { let id = UUID(); let name, number: String; var kind = ""
    func matches(_ q: String) -> Bool {
        let d = q.filter(\.isNumber)
        return name.localizedStandardContains(q) || (d.count >= 3 && number.filter(\.isNumber).contains(d))
    } }
struct TextThread: Identifiable, Equatable { let id: Int64; let number, name, text: String; let date: Date; let out: Bool; let unread: Int
    var title: String { !name.isEmpty ? name : number.isEmpty ? "Unknown sender" : number } }
struct TextMessage: Identifiable, Equatable { let id: String; let text: String; let date: Date; let out: Bool; var state = ""     // "", sending, failed
    var why = "" }
/// The conversation on screen. A new one has id 0 until the phone files the first message.
struct Chat: Equatable { var id: Int64; let number, title: String }
struct Transfer: Identifiable { let id: Int; let name: String; let toPhone: Bool; let size: Int64; var done: Int64 = 0; var state = 0; var url: URL? } // 0 going, 1 ok, 2 failed

/// A paired phone and everything the Mac knows about it. Main thread only.
final class Phone: ObservableObject, Identifiable {
    let id: String
    @Published var name: String
    @Published var online = false
    @Published var battery = -1
    @Published var charging = false
    @Published var canControl = false
    @Published var canNotify = false
    @Published var canCall = false
    @Published var canAudio = false
    @Published var canVoice = false               // its call helper is running
    @Published var sdk = 0
    @Published var mirror = "off"                 // off, asking, on, paused
    @Published var locked = false
    @Published var unlocking = false
    @Published var unlockProblem: String?
    @Published var video = CGSize(width: 9, height: 20)
    @Published var call: Call?
    @Published var notes: [Note] = []
    @Published var log: [LogItem] = []
    @Published var people: [Person] = []
    @Published var sim = ""
    @Published var canText = false
    @Published var texts: [TextThread] = []
    @Published var chat: Chat?
    @Published var messages: [TextMessage] = []
    @Published var outgoing: [TextMessage] = []
    @Published var code: Code?
    private var newestText: Date?
    @Published private var readUpTo: [Int64: Date] = [:]
    @Published var transfers: [Transfer] = []
    @Published var problem: String?
    var link: Link?
    var trying: Link?
    var tries = 0
    let picture = VideoLayer()
    let sound = SoundOut()
    unowned let app: AppModel

    init(id: String, name: String, app: AppModel) { self.id = id; self.name = name; self.app = app }

    // MARK: connection

    func attach(_ l: Link) {
        link = l; trying = nil; online = true; problem = nil
        l.onVideo = { [picture] in picture.feed($0) }
        l.onAudio = { [sound] in sound.feed($0) }
        l.onCall = { [audio = app.audio] in audio.feed($0) }
        l.onFile = { [weak self] d in self?.files.async { self?.chunk(d) } }
        l.onJSON = { [weak self] m in
            // File messages must stay in order with the chunks around them.
            if let t = m["t"] as? String, t == "file" || t == "fileEnd" { self?.files.async { self?.fileMessage(t, m) } }
            else { DispatchQueue.main.async { self?.handle(m) } }
        }
        l.onEnd = { [weak self, weak l] why in DispatchQueue.main.async { if let self, self.link === l { self.detach(why) } } }
        send("status"); send("callLog"); send("allContacts"); send("texts")     // after a first pairing, the phone's own status came too early
        if let c = chat, c.id != 0 { send("thread", ["id": c.id]) }
    }

    /// The chosen country, else the SIM's, else the Mac's.
    var country: Country { Country.find(Settings.d.string(forKey: "country") ?? "") ?? Country.find(sim) ?? Country.find(Locale.current.region?.identifier ?? "") ?? Country.find("IN")! }

    private func detach(_ why: String?) {
        link = nil; online = false; mirror = "off"; canVoice = false
        app.mirrorEnded(self)
        if call != nil { call = nil; app.callChanged(self) }
        files.async { self.abandon() }
        for i in transfers.indices where transfers[i].state == 0 { transfers[i].state = 2 }
        for i in outgoing.indices where outgoing[i].state == "sending" { outgoing[i].state = "failed"; outgoing[i].why = "The phone disconnected, so this may not have been sent." }
    }

    // MARK: texts

    /// Same person, however the number is written.
    static func sameNumber(_ a: String, _ b: String) -> Bool {
        let x = a.filter(\.isNumber), y = b.filter(\.isNumber)
        if a.contains(where: \.isLetter) || b.contains(where: \.isLetter) || min(x.count, y.count) < 7 { return a == b }
        return x.suffix(10) == y.suffix(10)
    }
    func unread(_ t: TextThread) -> Int { chat?.id == t.id || readUpTo[t.id].map { $0 >= t.date } == true ? 0 : t.unread }
    var unreadTexts: Int { texts.reduce(0) { $0 + unread($1) } }

    func openChat(_ t: TextThread) { show(Chat(id: t.id, number: t.number, title: t.title)) }
    func openChat(number: String, name: String) {
        if let t = texts.first(where: { Self.sameNumber($0.number, number) }) { openChat(t) } else {
            let known = name.isEmpty ? people.first { Self.sameNumber($0.number, number) }?.name ?? number : name
            show(Chat(id: 0, number: number, title: known))
        }
    }
    private func show(_ c: Chat) { closeChat(); chat = c; if c.id != 0 { send("thread", ["id": c.id]) } }
    func closeChat() {
        if let c = chat, let t = texts.first(where: { $0.id == c.id }) { readUpTo[c.id] = t.date }
        chat = nil; messages = []; outgoing = []
    }
    func sendText(_ text: String) {
        guard let c = chat, online else { return }
        let m = TextMessage(id: UUID().uuidString, text: text, date: Date(), out: true, state: "sending")
        outgoing.append(m); send("sendText", ["number": c.number, "text": text, "key": m.id, "id": c.id])
    }
    private var sentKeys: Set<String> = []
    private func textSent(_ key: String, _ ok: Bool, _ why: String) {
        guard let i = outgoing.firstIndex(where: { $0.id == key }) else { return }
        if ok { outgoing[i].state = ""; sentKeys.insert(key); send("texts") } else { outgoing[i].state = "failed"; outgoing[i].why = why }
    }
    private func gotTexts(_ list: [TextThread]) {
        texts = list
        let newest = list.map(\.date).max() ?? .distantPast
        if let old = newestText, let t = list.first(where: { !$0.out && $0.date > old && Date().timeIntervalSince($0.date) < 300 && Code.find(in: $0.text) != nil }), let c = Code.find(in: t.text) {
            code = Code(code: c, from: t.title, at: Date()); Alerts.shared.show(code!, from: self)
        }
        newestText = max(newest, newestText ?? .distantPast)
        guard var c = chat else { return }
        if c.id == 0, let t = list.first(where: { Self.sameNumber($0.number, c.number) }) { c.id = t.id; chat = c }
        if c.id != 0 { send("thread", ["id": c.id]) }
    }
    private func gotThread(_ id: Int64, _ list: [TextMessage]) {
        guard chat?.id == id else { return }
        messages = list
        outgoing.removeAll { sentKeys.contains($0.id) }; sentKeys = []       // now in the phone's own list
    }

    func unlock(_ pin: String) { unlocking = true; unlockProblem = nil; send("unlock", ["pin": pin]) }
    func send(_ t: String, _ m: Msg = [:]) { link?.send(m.merging(["t": t]) { $1 }) }

    private func handle(_ m: Msg) {
        func s(_ k: String) -> String { m[k] as? String ?? "" }
        func b(_ k: String) -> Bool { m[k] as? Bool ?? false }
        switch s("t") {
        case "status":
            if !s("name").isEmpty, s("name") != name { name = s("name"); app.savePhones() }
            battery = m["battery"] as? Int ?? -1; charging = b("charging")
            canControl = b("canControl"); canNotify = b("canNotify"); canCall = b("canCall"); canAudio = b("canAudio"); locked = b("locked"); sim = s("sim"); canText = b("canText"); canVoice = b("canVoice"); sdk = m["sdk"] as? Int ?? 0
            // Sleeping phones can miss Bonjour queries, so remember where this one is.
            if !s("ip").isEmpty { Settings.d.set("\(s("ip"))|\(m["port"] as? Int ?? 47800)", forKey: "addr.\(id)") }
        case "lock": locked = b("locked"); if !locked { unlockProblem = nil; unlocking = false }
        case "unlock":
            unlocking = false; if b("ok") { locked = false }
            unlockProblem = b("ok") ? nil : ["wrong": "That didn't unlock it. Check the PIN and try again.", "off": "On the phone, turn on Mouse and keyboard in Tandem first."][s("why")] ?? "The keypad didn't open. Unlock it on the phone this time."
        case "video": video = CGSize(width: m["w"] as? Int ?? 9, height: m["h"] as? Int ?? 20); picture.expectNew(); app.mirrorSized(self)
        case "mirror":
            mirror = s("state")
            if mirror == "off" {
                app.mirrorEnded(self)
                switch s("why") {
                case "denied": problem = "Mirroring wasn't allowed on the phone."
                case "ended": problem = "Mirroring stopped because the phone was locked or sharing was turned off there."
                case "blocked": problem = "On the phone, open Tandem and turn on Mouse and keyboard. Then mirroring starts without anyone tapping the phone."
                case "failed": problem = "The phone could not start mirroring. Try again."
                default: break
                }
            } else { problem = nil }
        case "voice": app.audio.heard(from: self, s("state"), s("why"))
        case "call":
            let st = s("state")
            call = st == "idle" ? nil : Call(state: st, number: s("number"), name: s("name"), incoming: b("incoming"),
                                             since: st == call?.state ? call!.since : Date())
            app.callChanged(self)
            if st == "idle" { DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { self.send("callLog") } }
        case "callLog": log = (m["items"] as? [Msg] ?? []).map { LogItem(name: $0["name"] as? String ?? "", number: $0["number"] as? String ?? "", type: $0["type"] as? Int ?? 0,
            date: Date(timeIntervalSince1970: ($0["date"] as? Double ?? 0) / 1000), secs: $0["secs"] as? Int ?? 0) }
        case "texts": gotTexts((m["items"] as? [Msg] ?? []).map { TextThread(id: ($0["id"] as? NSNumber)?.int64Value ?? 0, number: $0["number"] as? String ?? "", name: $0["name"] as? String ?? "", text: $0["text"] as? String ?? "",
            date: Date(timeIntervalSince1970: ($0["date"] as? Double ?? 0) / 1000), out: $0["out"] as? Bool ?? false, unread: $0["unread"] as? Int ?? 0) })
        case "thread": gotThread((m["id"] as? NSNumber)?.int64Value ?? 0, (m["items"] as? [Msg] ?? []).map { let k = $0["type"] as? Int ?? 1
            return TextMessage(id: "\(($0["id"] as? NSNumber)?.int64Value ?? 0)", text: $0["text"] as? String ?? "", date: Date(timeIntervalSince1970: ($0["date"] as? Double ?? 0) / 1000), out: k != 1, state: k == 5 ? "failed" : k == 4 || k == 6 ? "sending" : "") })
        case "textSent": textSent(s("key"), b("ok"), s("why"))
        case "allContacts": people = (m["items"] as? [Msg] ?? []).map { Person(name: $0["name"] as? String ?? "", number: $0["number"] as? String ?? "", kind: $0["kind"] as? String ?? "") }
        case "notif":
            let n = Note(id: s("key"), app: s("app"), title: s("title"), text: s("text"), time: Date(timeIntervalSince1970: (m["time"] as? Double ?? 0) / 1000),
                         icon: Data(base64Encoded: s("icon")).flatMap(NSImage.init(data:)), canReply: b("canReply"))
            notes.removeAll { $0.id == n.id }; notes.insert(n, at: 0)
            if notes.count > 100 { notes.removeLast() }
            if !b("old") { Alerts.shared.show(n, from: self) }
        case "notifGone": notes.removeAll { $0.id == s("key") }; Alerts.shared.remove(s("key"), from: self)
        case "clip":
            NSPasteboard.general.clearContents(); NSPasteboard.general.setString(s("text"), forType: .string)
            app.lastPaste = NSPasteboard.general.changeCount
            Alerts.shared.info("Copied from \(name)", s("text"))
        case "fileDone": finish(m["id"] as? Int ?? 0, toPhone: true, ok: b("ok"))
        case "error": problem = s("text")
        default: break
        }
    }

    // MARK: files

    private let files = DispatchQueue(label: "tandem.files")
    private struct Inbox { let h: FileHandle; let part: URL; let name: String; var got: Int64 }
    private var inbox: [Int: Inbox] = [:]          // only touched on `files`
    private var nextID = 1

    private func finish(_ id: Int, toPhone: Bool, ok: Bool, url: URL? = nil) {
        if let i = transfers.firstIndex(where: { $0.id == id && $0.toPhone == toPhone }) { transfers[i].state = ok ? 1 : 2; transfers[i].url = url }
    }

    private func fileMessage(_ t: String, _ m: Msg) {
        guard let id = m["id"] as? Int else { return }
        let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
        if t == "file" {
            // The name comes from the phone: keep only a plain file name.
            var name = (m["name"] as? String ?? "file").components(separatedBy: CharacterSet(charactersIn: "/:\\").union(.controlCharacters)).joined(separator: "_")
            while name.hasPrefix(".") { name.removeFirst() }
            if name.isEmpty { name = "file" }
            let part = downloads.appendingPathComponent(".tandem-\(UUID().uuidString).part")
            FileManager.default.createFile(atPath: part.path, contents: nil)
            guard let h = try? FileHandle(forWritingTo: part) else { return }
            inbox[id] = Inbox(h: h, part: part, name: String(name.suffix(150)), got: 0)
            let size = (m["size"] as? NSNumber)?.int64Value ?? 0
            DispatchQueue.main.async { self.transfers.removeAll { $0.id == id && !$0.toPhone }; self.transfers.insert(Transfer(id: id, name: name, toPhone: false, size: size), at: 0) }
        } else if let f = inbox.removeValue(forKey: id) {
            try? f.h.close()
            let ok = m["ok"] as? Bool ?? false && f.got == (m["size"] as? NSNumber)?.int64Value
            var to = downloads.appendingPathComponent(f.name)
            var n = 2
            while FileManager.default.fileExists(atPath: to.path) {
                let u = URL(fileURLWithPath: f.name), e = u.pathExtension
                to = downloads.appendingPathComponent(u.deletingPathExtension().lastPathComponent + " \(n)" + (e.isEmpty ? "" : "." + e)); n += 1
            }
            let moved = ok && (try? FileManager.default.moveItem(at: f.part, to: to)) != nil
            if !moved { try? FileManager.default.removeItem(at: f.part) }
            DispatchQueue.main.async { self.finish(id, toPhone: false, ok: moved, url: to); if moved { Alerts.shared.info("File from \(self.name)", to.lastPathComponent) } }
        }
    }

    private func chunk(_ d: Data) {
        guard d.count > 4 else { return }
        let id = Int(d.prefix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) })
        guard inbox[id] != nil else { return }
        try? inbox[id]!.h.write(contentsOf: d.dropFirst(4))
        inbox[id]!.got += Int64(d.count - 4)
        progress(id, false, inbox[id]!.got)
    }

    private func progress(_ id: Int, _ toPhone: Bool, _ got: Int64) {
        guard got % (1 << 20) < 65_536 else { return }      // about once a megabyte
        DispatchQueue.main.async { if let i = self.transfers.firstIndex(where: { $0.id == id && $0.toPhone == toPhone }) { self.transfers[i].done = got } }
    }

    private func abandon() { inbox.values.forEach { try? $0.h.close(); try? FileManager.default.removeItem(at: $0.part) }; inbox = [:] }

    func sendFiles(_ urls: [URL]) {
        guard let link else { problem = "Connect the phone first."; return }
        for u in urls {
            guard let v = try? u.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey]), v.isDirectory != true, let h = try? FileHandle(forReadingFrom: u)
            else { problem = "“\(u.lastPathComponent)” is a folder or can't be read. Compress it first."; continue }
            let id = nextID; nextID += 1
            transfers.insert(Transfer(id: id, name: u.lastPathComponent, toPhone: true, size: Int64(v.fileSize ?? 0)), at: 0)
            link.send(["t": "file", "id": id, "name": u.lastPathComponent, "size": v.fileSize ?? 0])
            pump(link, h, id, 0)
        }
    }

    /// Sends the next chunk only once the last has left, so a big file never delays touches.
    private func pump(_ l: Link, _ h: FileHandle, _ id: Int, _ sent: Int64) {
        files.async {
            guard let d = try? h.read(upToCount: 65_536), !d.isEmpty else { try? h.close(); l.send(["t": "fileEnd", "id": id, "ok": true]); return }
            var n = UInt32(id).bigEndian
            l.sendChunk(Data(bytes: &n, count: 4) + d) { ok in
                guard ok else { try? h.close(); return }
                self.progress(id, true, sent + Int64(d.count)); self.pump(l, h, id, sent + Int64(d.count))
            }
        }
    }
}
