import Foundation
import IOBluetooth

/// Pairs the phone with this Mac for call audio.
/// The phone starts it, aimed at this Mac's own Bluetooth address, so no other device can be picked by mistake.
/// (Starting from the Mac doesn't work: macOS ignores IOBluetoothDevicePair.replyUserConfirmation.)
final class BluetoothSetup: ObservableObject {
    enum Step: Equatable { case idle, asking, done, failed(String) }
    @Published private(set) var step = Step.idle
    private weak var phone: Phone?
    private var finished: (String) -> Void = { _ in }
    private var limit: DispatchWorkItem?

    /// Exact on purpose: a similar name could be somebody else's phone.
    static func same(_ a: String, _ b: String) -> Bool { !a.isEmpty && a.caseInsensitiveCompare(b) == .orderedSame }

    func start(_ p: Phone, finished: @escaping (String) -> Void) {
        cancel()
        guard let c = IOBluetoothHostController.default(), c.powerState == kBluetoothHCIPowerStateON, let me = c.addressAsString() else { step = .failed("Turn on Bluetooth on this Mac and allow it for Tandem."); return }
        phone = p; self.finished = finished; step = .asking
        p.send("btPair", ["mac": me])
        after(180) { [weak self] in self?.step = .failed("The phone didn't answer. Unlock it and try again.") }
    }

    func cancel() { limit?.cancel(); step = .idle }

    /// The phone says whether it is paired with this Mac now.
    func bonded(_ p: Phone, ok: Bool, why: String) {
        guard step == .asking, p === phone else { return }
        log.info("bluetooth setup: phone says \(ok) \(why, privacy: .public)")
        guard ok else {
            limit?.cancel()
            step = .failed(why == "off" ? "Turn on Bluetooth on the phone and try again." : why == "denied" ? "Allow Tandem to use Bluetooth on the phone, then try again." : "Pairing wasn't finished. Accept it on both the Mac and the phone within 30 seconds.")
            return
        }
        find(p, 12)
    }

    /// macOS can take a moment to list it.
    private func find(_ p: Phone, _ tries: Int) {
        guard step == .asking else { return }
        let e = HandsFree.entries(for: p.app.btName(p))
        if e.count == 1 { limit?.cancel(); step = .done; finished(e[0].address) }
        else if tries > 0 { DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.find(p, tries - 1) } }
        else { limit?.cancel(); step = .failed(e.isEmpty ? "The phone thinks it is paired, but this Mac doesn't. Remove this Mac in the phone's Bluetooth settings and try again." : "Two paired phones are called \(p.app.btName(p)). Rename one and try again.") }
    }

    private func after(_ s: Double, _ f: @escaping () -> Void) { limit?.cancel(); let w = DispatchWorkItem(block: f); limit = w; DispatchQueue.main.asyncAfter(deadline: .now() + s, execute: w) }
}
