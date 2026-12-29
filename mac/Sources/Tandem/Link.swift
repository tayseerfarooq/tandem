import CryptoKit
import Foundation
import Network

typealias Msg = [String: Any]

/// One connection to a phone. Everything runs on `q`; callbacks arrive there too.
final class Link {
    enum Goal { case pair, session(phoneID: String, key: Data) }
    let q = DispatchQueue(label: "tandem.link", qos: .userInteractive)
    private let conn: NWConnection
    private let goal: Goal
    private var sealer: Sealer!, opener: Sealer!
    private(set) var phoneID = "", phoneName = ""
    private var pairKey = Data()
    private var mineOK = false, theirsOK = false, ended = false
    private var ping: DispatchSourceTimer?
    private var lastHeard = Date()

    var onCode: (String, String) -> Void = { _, _ in }          // phone name, code
    var onReady: (Link, Data) -> Void = { _, _ in }             // pair key, to store after pairing
    var onJSON: (Msg) -> Void = { _ in }
    var onVideo: (Data) -> Void = { _ in }
    var onAudio: (Data) -> Void = { _ in }
    var onFile: (Data) -> Void = { _ in }
    var onCall: (Data) -> Void = { _ in }
    private var callBacklog = 0
    var onEnd: (String?) -> Void = { _ in }

    init(_ endpoint: NWEndpoint, _ goal: Goal) {
        let tcp = NWProtocolTCP.Options(); tcp.noDelay = true; tcp.connectionTimeout = 6
        let p = NWParameters(tls: nil, tcp: tcp); p.includePeerToPeer = false; p.serviceClass = .interactiveVideo
        conn = NWConnection(to: endpoint, using: p); self.goal = goal
    }

    func start() {
        conn.stateUpdateHandler = { [weak self] s in
            log.info("link \(String(describing: s), privacy: .public)")
            switch s {
            case .ready: self?.hello()
            case .failed(let e): self?.end(e.localizedDescription)
            case .waiting(let e): self?.end(e.localizedDescription)
            default: break
            }
        }
        conn.start(queue: q)
        q.asyncAfter(deadline: .now() + 8) { [weak self] in if let self, self.conn.state != .ready { self.end("The phone can't be reached on this Wi-Fi.") } }
    }

    func close(_ why: String? = nil) { q.async { self.end(why) } }

    private func end(_ why: String?) {
        guard !ended else { return }
        ended = true; log.info("link ended: \(why ?? "closed", privacy: .public)"); ping?.cancel(); conn.cancel(); onEnd(why)
    }

    // MARK: frames

    private func raw(_ d: Data, done: ((NWError?) -> Void)? = nil) {
        var n = UInt32(d.count).bigEndian
        conn.send(content: Data(bytes: &n, count: 4) + d, completion: .contentProcessed { [weak self] e in
            if let e { self?.end(e.localizedDescription) }
            done?(e)
        })
    }
    private func plain(_ m: Msg) { raw(try! JSONSerialization.data(withJSONObject: m)) }

    private func read(max: Int, _ then: @escaping (Data) throws -> Void) {
        conn.receive(minimumIncompleteLength: 4, maximumLength: 4) { [weak self] d, _, _, e in
            guard let self, !self.ended else { return }
            guard let d, d.count == 4 else { return self.end(e?.localizedDescription ?? "The phone closed the connection.") }
            let n = Int(d.reduce(UInt32(0)) { $0 << 8 | UInt32($1) })
            guard n > 0, n <= max else { return self.end("Unexpected data from the phone.") }
            self.conn.receive(minimumIncompleteLength: n, maximumLength: n) { d, _, _, e in
                guard !self.ended else { return }
                guard let d, d.count == n else { return self.end(e?.localizedDescription ?? "The phone closed the connection.") }
                do { try then(d) } catch { self.end(error.localizedDescription) }
            }
        }
    }

    private func readPlain(_ then: @escaping (Msg) throws -> Void) {
        read(max: 4096) { d in
            guard let m = try JSONSerialization.jsonObject(with: d) as? Msg else { throw LinkError("Unexpected data from the phone.") }
            if m["t"] as? String == "no" {
                throw LinkError(m["why"] as? String == "closed" ? "On the phone, open Tandem and tap Pair a Mac, then try again." : "This phone no longer knows this Mac. Pair again.")
            }
            try then(m)
        }
    }

    func send(_ m: Msg) {
        q.async {
            guard self.sealer != nil, !self.ended, let d = try? JSONSerialization.data(withJSONObject: m) else { return }
            self.seal(0, d)
        }
    }
    private func seal(_ type: UInt8, _ d: Data, done: ((NWError?) -> Void)? = nil) {
        guard let c = try? sealer.seal(Data([type]) + d) else { return end("Encryption failed.") }
        raw(c, done: done)
    }
    /// Call sound. Dropped, never queued, when the Wi-Fi can't keep up.
    func sendCall(_ d: Data) { q.async { guard self.sealer != nil, !self.ended, self.callBacklog < 15 else { return }; self.callBacklog += 1; self.seal(4, d) { _ in self.q.async { self.callBacklog -= 1 } } } }
    func sendChunk(_ d: Data, done: @escaping (Bool) -> Void) {
        q.async { self.ended ? done(false) : self.seal(3, d) { done($0 == nil) } }
    }

    // MARK: handshake

    private func bytes(_ m: Msg, _ k: String) throws -> Data {
        guard let s = m[k] as? String, let d = Data(base64Encoded: s) else { throw LinkError("Unexpected data from the phone.") }
        return d
    }
    private func deadline(_ s: Double) { q.asyncAfter(deadline: .now() + s) { [weak self] in if let self, self.ping == nil { self.end("The phone did not answer in time.") } } }

    private func hello() {
        let me = P256.KeyAgreement.PrivateKey(), pub = me.publicKey.x963Representation, nonce = Crypto.random(32)
        func transcript(_ m: Msg) throws -> Data {
            phoneID = m["id"] as? String ?? ""; phoneName = String((m["name"] as? String ?? "Android phone").prefix(60))
            return Crypto.sha256(pub, nonce, try bytes(m, "pub"), try bytes(m, "nonce"), Data(Settings.macID.utf8), Data(phoneID.utf8))
        }
        func keys(_ shared: Data, _ key: Data, _ th: Data) {
            sealer = Sealer(Crypto.hkdf(shared, key, Data("tandem m2p".utf8) + th))
            opener = Sealer(Crypto.hkdf(shared, key, Data("tandem p2m".utf8) + th))
        }
        switch goal {
        case .pair:
            deadline(150)
            plain(["t": "pair", "id": Settings.macID, "name": Settings.macName, "commit": Crypto.sha256(pub, nonce).base64EncodedString()])
            readPlain { [self] m in
                let th = try transcript(m), shared = try Crypto.agree(me, bytes(m, "pub"))
                plain(["pub": pub.base64EncodedString(), "nonce": nonce.base64EncodedString()])
                pairKey = Crypto.hkdf(shared, th, Data("tandem pair".utf8))
                keys(shared, pairKey, th)
                onCode(phoneName, Crypto.code(shared, th))
                read(max: 4096) { [self] d in
                    guard try json(opener.open(d))?["t"] as? String == "pairOk" else { throw LinkError("Pairing was cancelled on the phone.") }
                    theirsOK = true; finishPairing()
                }
            }
        case let .session(wanted, key):
            deadline(12)
            plain(["t": "session", "id": Settings.macID, "pub": pub.base64EncodedString(), "nonce": nonce.base64EncodedString()])
            readPlain { [self] m in
                let th = try transcript(m)
                guard phoneID == wanted, HMAC<SHA256>.isValidAuthenticationCode(try bytes(m, "mac"), authenticating: Data("phone".utf8) + th, using: SymmetricKey(data: key))
                else { throw LinkError("This isn't the phone you paired.") }
                plain(["mac": Crypto.hmac(key, Data("mac".utf8) + th).base64EncodedString()])
                keys(try Crypto.agree(me, bytes(m, "pub")), key, th)
                pairKey = key; live()
            }
        }
    }

    func confirmCode() { q.async { self.mineOK = true; self.seal(0, try! JSONSerialization.data(withJSONObject: ["t": "pairOk"])); self.finishPairing() } }
    private func finishPairing() { if mineOK && theirsOK { live() } }

    private func json(_ d: Data) -> Msg? { d.first == 0 ? (try? JSONSerialization.jsonObject(with: d.dropFirst())) as? Msg : nil }

    private func live() {
        lastHeard = Date()
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now() + 5, repeating: 5)
        t.setEventHandler { [weak self] in
            guard let self else { return }
            if Date().timeIntervalSince(self.lastHeard) > 16 { return self.end("The phone stopped answering.") }
            self.send(["t": "ping"])
        }
        t.resume(); ping = t
        onReady(self, pairKey)
        loop()
    }

    private func loop() {
        read(max: 8 << 20) { [self] d in
            let f = try opener.open(d); lastHeard = Date()
            let body = Data(f.dropFirst())
            switch f.first {
            case 0: if let m = json(f), m["t"] as? String != "pong" { onJSON(m) }
            case 1: onVideo(body)
            case 2: onAudio(body)
            case 3: onFile(body)
            case 4: onCall(body)
            default: break
            }
            loop()
        }
    }
}
