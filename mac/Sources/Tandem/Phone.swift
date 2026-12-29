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
        l.onFile = { [weak self] d in self?.files.async { self?.chunk(d) } }
        l.onJSON = { [weak self] m in
            // File messages must stay in order with the chunks around them.
            if let t = m["t"] as? String, t == "file" || t == "fileEnd" { self?.files.async { self?.fileMessage(t, m) } }
            else { DispatchQueue.main.async { self?.handle(m) } }
        }
        l.onEnd = { [weak self, weak l] why in DispatchQueue.main.async { if let self, self.link === l { self.detach(why) } } }
        send("callLog"); send("allContacts")
    }

    /// The chosen country, else the SIM's, else the Mac's.
    var country: Country { Country.find(Settings.d.string(forKey: "country") ?? "") ?? Country.find(sim) ?? Country.find(Locale.current.region?.identifier ?? "") ?? Country.find("IN")! }

    private func detach(_ why: String?) {
        link = nil; online = false; mirror = "off"
        app.mirrorEnded(self)
        if call != nil { call = nil; app.callChanged(self) }
        files.async { self.abandon() }
        for i in transfers.indices where transfers[i].state == 0 { transfers[i].state = 2 }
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
            canControl = b("canControl"); canNotify = b("canNotify"); canCall = b("canCall"); canAudio = b("canAudio"); locked = b("locked"); sim = s("sim")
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
                case "failed": problem = "The phone could not start mirroring. Try again."
                default: break
                }
            } else { problem = nil }
        case "call":
            let st = s("state")
            call = st == "idle" ? nil : Call(state: st, number: s("number"), name: s("name"), incoming: b("incoming"),
                                             since: st == call?.state ? call!.since : Date())
            app.callChanged(self)
            if st == "idle" { DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { self.send("callLog") } }
        case "callLog": log = (m["items"] as? [Msg] ?? []).map { LogItem(name: $0["name"] as? String ?? "", number: $0["number"] as? String ?? "", type: $0["type"] as? Int ?? 0,
            date: Date(timeIntervalSince1970: ($0["date"] as? Double ?? 0) / 1000), secs: $0["secs"] as? Int ?? 0) }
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
