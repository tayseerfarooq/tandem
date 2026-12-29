import Foundation

/// Starts the call helper on the phone with adb. It then keeps running without the cable until the phone restarts.
final class HelperSetup: ObservableObject {
    enum Step: Equatable { case idle, working, failed(String) }
    @Published private(set) var step = Step.idle
    private let q = DispatchQueue(label: "tandem.helper")
    private var busy = false, last = Date.distantPast

    static let adb: String? = [ProcessInfo.processInfo.environment["ANDROID_HOME"].map { $0 + "/platform-tools/adb" }, NSHomeDirectory() + "/Library/Android/sdk/platform-tools/adb", "/opt/homebrew/bin/adb", "/usr/local/bin/adb"]
        .compactMap { $0 }.first { FileManager.default.isExecutableFile(atPath: $0) }

    /// After the first set-up, puts it back by itself whenever the phone is on a cable (or wireless debugging) and it isn't running.
    func keep(_ p: Phone) {
        guard Settings.d.bool(forKey: "helper.\(p.id)"), p.online, !p.canVoice, p.sdk >= 33, Date().timeIntervalSince(last) > 20 else { return }
        start(p, quiet: true)
    }

    func start(_ p: Phone, quiet: Bool = false) {
        guard !busy else { return }
        guard let adb = Self.adb else { if !quiet { step = .failed("Install adb first: brew install android-platform-tools") }; return }
        busy = true; last = Date(); if !quiet { step = .working }
        let id = p.id
        q.async {
            let why = Self.launch(adb, id)
            DispatchQueue.main.async {
                if why == nil { Settings.d.set(true, forKey: "helper.\(id)") }
                log.info("call helper: \(why ?? "started", privacy: .public)")
                self.wait(p, quiet, why, 16)
            }
        }
    }
    private func wait(_ p: Phone, _ quiet: Bool, _ why: String?, _ left: Int) {
        if why == nil, !p.canVoice, left > 0 { DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.wait(p, quiet, why, left - 1) }; return }
        busy = false
        if quiet { return }
        step = p.canVoice ? .idle : .failed(why ?? "It started but didn't reach Tandem on the phone. Open Tandem there and try again.")
    }

    private static func launch(_ adb: String, _ id: String) -> String? {
        guard !id.isEmpty, id.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" }) else { return "Unexpected phone name." }
        let rows = run(adb, ["devices"]).split(separator: "\n").dropFirst().map { $0.split(whereSeparator: \.isWhitespace).map(String.init) }.filter { $0.count >= 2 }
        for r in rows where r[1] == "device" {
            // Only this very phone: Tandem's key file there carries its ID.
            guard run(adb, ["-s", r[0], "shell", "ls /sdcard/Android/data/com.tayseer.tandem/files/helper-\(id).key 2>/dev/null"]).contains(id) else { continue }
            // Lets Tandem switch its own control service back on after the phone's "clear all" turns it off.
            _ = run(adb, ["-s", r[0], "shell", "pm grant com.tayseer.tandem android.permission.WRITE_SECURE_SETTINGS"])
            _ = run(adb, ["-s", r[0], "shell", "A=$(pm path com.tayseer.tandem | head -1 | cut -d: -f2); CLASSPATH=$A setsid nohup app_process /system/bin --nice-name=tandem_call_helper com.tayseer.tandem.CallHelper </dev/null >/dev/null 2>&1 &"])
            return nil
        }
        if rows.contains(where: { $0[1] == "unauthorized" }) { return "On the phone, allow USB debugging for this Mac, then try again." }
        return "Connect the phone by cable, with USB debugging on, then try again."
    }

    private static func run(_ path: String, _ args: [String]) -> String {
        let p = Process(), out = Pipe(); p.executableURL = URL(fileURLWithPath: path); p.arguments = args; p.standardOutput = out; p.standardError = FileHandle.nullDevice; p.standardInput = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return "" }
        let kill = DispatchWorkItem { p.terminate() }; DispatchQueue.global().asyncAfter(deadline: .now() + 10, execute: kill)
        let d = out.fileHandleForReading.readDataToEndOfFile(); kill.cancel(); return String(decoding: d, as: UTF8.self)
    }
}
