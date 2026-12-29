#if TANDEM_TEST
import AppKit
import Network

/// Test builds only: runs commands from a file so the real code paths can be checked without clicking.
enum TestDriver {
    static func start(_ app: AppModel) {
        let file = ProcessInfo.processInfo.environment["TANDEM_CMDS"] ?? "", out = file + ".out"
        FileManager.default.createFile(atPath: out, contents: nil)
        var done = 0
        func say(_ s: String) { let h = FileHandle(forWritingAtPath: out)!; h.seekToEndOfFile(); h.write(Data((s + "\n").utf8)); try? h.close() }
        Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { _ in
            let lines = ((try? String(contentsOfFile: file, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
            guard lines.count > done else { return }
            let a = lines[done].split(separator: " ", maxSplits: 1).map(String.init); done += 1
            let arg = a.count > 1 ? a[1] : "", n = arg.split(separator: " ").compactMap { Double($0) }
            let p = app.selected
            switch a[0] {
            case "pair": let h = arg.split(separator: ":"); app.pair(.hostPort(host: .init(String(h[0])), port: .init(String(h[1]))!), name: "test")
            case "confirm": app.confirmPairing()
            case "mirror": app.mirror(p!)
            case "close": app.closeMirrorForTest(p!)
            case "touch": p!.send("touch", ["a": Int(n[0]), "x": n[1], "y": n[2]])
            case "key": p!.send("key", ["k": arg])
            case "text": p!.send("text", ["s": arg])
            case "unlock": p!.unlock(arg)
            case "answer": app.answer(p!)
            case "hangup": p!.send("hangup")
            case "dial": app.dial(p!, arg)
            case "num": let b = arg.split(separator: " ").map(String.init); say("num \(b) -> " + Country.find(b[0])!.number(for: b[1]))
            case "dialtext": app.dialText = arg
            case "drop": p!.link?.close()
            case "tab": app.tab = Int(arg)!
            case "reply": let n = p!.notes.first { $0.canReply }; p!.send("notifReply", ["key": n?.id ?? "", "text": arg])
            case "code": say("code \(Code.find(in: arg) ?? "-")")
            case "chat": p!.openChat(number: arg, name: "")
            case "unchat": p!.closeChat()
            case "sms": p!.sendText(arg)
            case "clip": p!.send("clip", ["text": arg])
            case "file": p!.sendFiles([URL(fileURLWithPath: arg)])
            default: break
            }
            say("\(a[0]) | code=\(app.pairing?.code ?? "-") err=\(app.pairing?.error ?? "-") online=\(p?.online ?? false) mirror=\(p?.mirror ?? "-") size=\(p?.video ?? .zero) frames=\(p?.picture.frames ?? 0) sound=\(p?.sound.chunks ?? 0) locked=\(p?.locked ?? false) unlockErr=\(p?.unlockProblem ?? "-") call=\(p?.call.map { "\($0.state)/\($0.title)/in:\($0.incoming)" } ?? "-") notes=\(p?.notes.map { "\($0.app):\($0.title):\($0.text.prefix(40)):reply=\($0.canReply)" } ?? []) log=\(p?.log.count ?? 0) people=\(p?.people.prefix(4).map { "\($0.name):\($0.number)" } ?? []) canText=\(p?.canText ?? false) texts=\(p?.texts.map { "\($0.title):\($0.text.prefix(24)):u\(p!.unread($0))" } ?? []) code=\(p?.code?.code ?? "-") chat=\(p?.chat.map { "\($0.id)/\($0.title)" } ?? "-") msgs=\(p?.messages.map { "\($0.out ? ">" : "<")\($0.text.prefix(30))" } ?? []) out=\(p?.outgoing.map { "\($0.state):\($0.why)" } ?? []) sim=\(p?.country.id ?? "-") countries=\(Country.all.count) files=\(p?.transfers.map { "\($0.name):\($0.state)" } ?? []) caps=\(p?.canControl ?? false),\(p?.canNotify ?? false),\(p?.canCall ?? false),\(p?.canAudio ?? false) problem=\(p?.problem ?? "-")")
        }
    }
}
#endif
