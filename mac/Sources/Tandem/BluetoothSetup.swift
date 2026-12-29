import Foundation
import IOBluetooth

/// Finds the phone nearby and pairs it for call audio, so nobody has to dig through System Settings.
final class BluetoothSetup: NSObject, ObservableObject, IOBluetoothDeviceInquiryDelegate, IOBluetoothDevicePairDelegate {
    enum Step: Equatable { case idle, asking, looking, pairing, confirm(String), done, failed(String) }
    @Published private(set) var step = Step.idle
    private var inquiry: IOBluetoothDeviceInquiry?
    private var pair: IOBluetoothDevicePair?
    private var name = ""
    private var finished: (String) -> Void = { _ in }

    /// Exact on purpose: a similar name could be somebody else's phone.
    static func same(_ a: String, _ b: String) -> Bool { !a.isEmpty && a.caseInsensitiveCompare(b) == .orderedSame }

    private var phoneID = ""
    private var until = Date()
    private weak var phone: Phone?
    private var address: String?
    private var limit: DispatchWorkItem?

    func start(_ phone: Phone, finished: @escaping (String) -> Void) {
        cancel(); name = phone.name; phoneID = phone.id; self.phone = phone; address = nil; self.finished = finished; step = .asking
        phone.send("btSetup")              // phones hide from Bluetooth searches until their owner allows it
        let w = DispatchWorkItem { [weak self] in if self?.step == .asking { self?.step = .failed("The phone didn't answer. Unlock it and try again.") } }
        limit = w; DispatchQueue.main.asyncAfter(deadline: .now() + 300, execute: w)
    }

    /// The phone can be found now, and told us its exact Bluetooth name.
    func ready(_ phone: Phone, ok: Bool, name n: String) {
        guard step == .asking, phone.id == phoneID else { return }
        limit?.cancel()
        guard ok, !n.isEmpty else { step = .failed("The phone needs to allow this. Try again and tap Allow on the phone."); return }
        name = n; step = .looking; until = Date().addingTimeInterval(100); search()
    }

    /// One search lasts only seconds, so repeat for as long as the phone can be found.
    private func search() {
        guard let i = IOBluetoothDeviceInquiry(delegate: self) else { step = .failed("Bluetooth isn't available on this Mac."); return }
        i.inquiryLength = 20; i.updateNewDeviceNames = true; inquiry = i
        let r = i.start(); log.info("bluetooth setup: inquiry \(r)")
        if r != kIOReturnSuccess { step = .failed("Turn on Bluetooth on this Mac and allow it for Tandem.") }
    }

    func cancel() { limit?.cancel(); inquiry?.delegate = nil; inquiry?.stop(); inquiry = nil; pair?.delegate = nil; pair?.stop(); pair = nil; step = .idle }

    private func check(_ d: IOBluetoothDevice?) {
        guard step == .looking, let d, let n = d.name, d.deviceClassMajor == kBluetoothDeviceClassMajorPhone, Self.same(n, name) else { return }
        log.info("bluetooth setup: found the phone")
        inquiry?.delegate = nil; inquiry?.stop(); inquiry = nil
        guard let p = IOBluetoothDevicePair(device: d) else { step = .failed("Pairing couldn't start. Try again."); return }
        p.delegate = self; pair = p; step = .pairing
        let r = p.start(); if r != kIOReturnSuccess { step = .failed("Pairing couldn't start. Try again.") }
    }
    func deviceInquiryDeviceFound(_ sender: IOBluetoothDeviceInquiry!, device: IOBluetoothDevice!) { check(device) }
    func deviceInquiryDeviceNameUpdated(_ sender: IOBluetoothDeviceInquiry!, device: IOBluetoothDevice!, devicesRemaining: UInt32) { check(device) }
    func deviceInquiryComplete(_ sender: IOBluetoothDeviceInquiry!, error: IOReturn, aborted: Bool) {
        let all = sender.foundDevices() as? [IOBluetoothDevice] ?? []
        log.info("bluetooth setup: search ended, \(all.count) nearby, kinds \(all.map { "\($0.deviceClassMajor)/\($0.name == nil ? "unnamed" : Self.same($0.name, self.name) ? "match" : "other")" }.joined(separator: " "), privacy: .public)"); all.forEach(check)
        if step == .looking, !aborted, Date() < until { DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { if self.step == .looking { self.search() } } }
        else if step == .looking { step = .failed("\(name) wasn't found. Keep it unlocked and close to the Mac, and try again.") }
    }

    func devicePairingUserConfirmationRequest(_ sender: Any!, numericValue: BluetoothNumericValue) {
        // The system wants the answer right here. The person compares the numbers and decides on the phone;
        // nothing is used until the phone itself confirms, over the encrypted link, that it paired with this Mac.
        pair?.replyUserConfirmation(true)
        step = .confirm(String(format: "%06d", numericValue)); log.info("bluetooth setup: number shown")
    }

    /// The phone's own answer to "are you paired with this Mac?"
    func bonded(_ phone: Phone, _ ok: Bool) {
        guard step == .pairing, phone.id == phoneID, let a = address else { return }
        log.info("bluetooth setup: phone confirms \(ok)")
        if ok { step = .done; finished(a) } else { step = .failed("The phone isn't paired with this Mac. Try again.") }
    }
    func devicePairingFinished(_ sender: Any!, error: IOReturn) {
        log.info("bluetooth setup: finished \(error)")
        address = pair?.device()?.addressString; pair = nil
        if error == kIOReturnSuccess, address != nil, let phone, let me = IOBluetoothHostController.default()?.addressAsString() {
            step = .pairing; phone.send("btCheck", ["mac": me])
        } else { step = .failed("The phone didn't accept the pairing. Try again and tap Pair on the phone.") }
    }
}
