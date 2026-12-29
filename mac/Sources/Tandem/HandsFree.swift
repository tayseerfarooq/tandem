import CoreBluetooth
import Foundation
import IOBluetooth

/// Makes the Mac a Bluetooth headset for the phone, so calls can be heard and spoken here.
/// Android doesn't let apps touch call audio, so this is the only route without rooting.
/// Connects only for a call handled on the Mac, and lets go when the call ends.
final class HandsFree: NSObject, ObservableObject, IOBluetoothHandsFreeDeviceDelegate {
    @Published private(set) var state = "off"      // off, standby, connecting, ready, talking, failed
    private var address: String?
    private var hf: IOBluetoothHandsFreeDevice?
    private var wantAudio = false
    private var limit: DispatchWorkItem?

    /// Bluetooth entries for this one phone. Other phones, headsets, mice and so on are never offered or used.
    static func entries(for phone: String) -> [(name: String, address: String)] {
        let all = IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice] ?? []
        log.info("bluetooth: permission \(CBManager.authorization.rawValue), \(all.count) paired, classes \(all.map { "\($0.deviceClassMajor)/\($0.isHandsFreeAudioGateway)" }.joined(separator: " "), privacy: .public)")
        return all
            .filter { $0.deviceClassMajor == kBluetoothDeviceClassMajorPhone && BluetoothSetup.same($0.name ?? "", phone) }
            .map { ($0.name ?? $0.addressString, $0.addressString) }
    }

    var isSet: Bool { address != nil }

    /// Remembers which phone to use. Doesn't connect.
    func use(_ a: String?) { if a != address { release(); address = a }; if hf == nil { state = a == nil ? "off" : "standby" } }

    /// Brings the call's sound here, connecting first if needed.
    func talkHere() { wantAudio = true; tested = nil; connect() }

    /// Connects without a call, to show whether calls can use this Mac, then lets go.
    @Published private(set) var tested: Bool?
    private var testing = false
    func test() { guard hf == nil else { return }; tested = nil; testing = true; connect() }
    private func endTest(_ ok: Bool) {
        guard testing else { return }
        testing = false; tested = ok; log.info("call audio: test \(ok)")
        if !wantAudio { DispatchQueue.main.asyncAfter(deadline: .now() + 1) { if !self.wantAudio { self.callEnded() } } }
    }

    private func connect() {
        guard let address else { return }
        if let hf, hf.isConnected { return hf.transferAudioToComputer() }
        guard hf == nil else { return }                 // already connecting
        guard let d = IOBluetoothDevice(addressString: address), d.isPaired(), d.deviceClassMajor == kBluetoothDeviceClassMajorPhone, let h = IOBluetoothHandsFreeDevice(device: d, delegate: self) else { state = "failed"; endTest(false); return }
        hf = h; state = "connecting"; ChannelFix.apply(); h.connect()
        let w = DispatchWorkItem { [weak self] in if let self, self.state == "connecting" { log.error("call audio: timed out"); self.release(); self.state = "failed"; self.endTest(false) } }
        limit = w; DispatchQueue.main.asyncAfter(deadline: .now() + 15, execute: w)
    }

    /// A dialled call may only accept sound once it is really under way.
    func callActive() { if wantAudio, state == "ready" { hf?.transferAudioToComputer() } }
    func talkOnPhone() { wantAudio = false; hf?.transferAudioToPhone() }
    func callEnded() { release(); state = address == nil ? "off" : "standby" }
    func mute(_ on: Bool) { hf?.isInputMuted = on }

    private func release() {
        wantAudio = false; limit?.cancel()
        guard let h = hf else { return }
        hf = nil
        if h.isSCOConnected() { h.disconnectSCO() }
        h.disconnect()
    }

    /// Callbacks can arrive late, for a connection that was already let go.
    private func on(_ d: IOBluetoothHandsFree?, _ what: String, _ status: NSNumber?, _ f: @escaping (Bool) -> Void) {
        DispatchQueue.main.async {
            log.info("call audio: \(what, privacy: .public) \(status?.intValue ?? 0)")
            if let d, d === self.hf { f((status?.intValue ?? 0) == 0) }
        }
    }
    func handsFree(_ device: IOBluetoothHandsFree!, connected status: NSNumber!) {
        on(device, "connected", status) { ok in
            self.limit?.cancel()
            if ok { self.state = "ready"; if self.wantAudio { self.hf?.transferAudioToComputer() }; self.endTest(true) } else { self.release(); self.state = "failed"; self.endTest(false) }
        }
    }
    func handsFree(_ device: IOBluetoothHandsFree!, disconnected status: NSNumber!) { on(device, "disconnected", status) { _ in self.hf = nil; self.state = "failed" } }
    func handsFree(_ device: IOBluetoothHandsFree!, scoConnectionOpened status: NSNumber!) { on(device, "sound opened", status) { self.state = $0 ? "talking" : "ready" } }
    func handsFree(_ device: IOBluetoothHandsFree!, scoConnectionClosed status: NSNumber!) { on(device, "sound closed", status) { _ in self.state = "ready" } }
}

/// On macOS 26, getRFCOMMChannelID answers 1 for a phone's hands-free service whatever the phone advertises, so calls
/// never connect. Inside this app only, read the channel from the phone's own service record instead.
private enum ChannelFix {
    static func apply() { _ = once }
    private static let once: Void = {
        let sel = #selector(IOBluetoothSDPServiceRecord.getRFCOMMChannelID(_:))
        guard let m = class_getInstanceMethod(IOBluetoothSDPServiceRecord.self, sel) else { return }
        typealias Get = @convention(c) (AnyObject, Selector, UnsafeMutablePointer<BluetoothRFCOMMChannelID>?) -> IOReturn
        let original = unsafeBitCast(method_getImplementation(m), to: Get.self)
        let better: @convention(block) (AnyObject, UnsafeMutablePointer<BluetoothRFCOMMChannelID>?) -> IOReturn = { me, out in
            if let out, let c = (me as? IOBluetoothSDPServiceRecord).flatMap(channel) { out.pointee = c; return kIOReturnSuccess }
            return original(me, sel, out)
        }
        method_setImplementation(m, imp_implementationWithBlock(better))
    }()

    /// Attribute 4 lists the protocols; RFCOMM is UUID 3, followed by its channel.
    private static func channel(_ r: IOBluetoothSDPServiceRecord) -> BluetoothRFCOMMChannelID? {
        guard let list = r.getAttributeDataElement(4)?.getArrayValue() as? [IOBluetoothSDPDataElement] else { return nil }
        for p in list {
            guard let e = p.getArrayValue() as? [IOBluetoothSDPDataElement], e.count >= 2, e[0].getUUIDValue()?.isEqual(to: IOBluetoothSDPUUID(uuid16: 3)) == true,
                  let n = e[1].getNumberValue()?.intValue, (1...30).contains(n) else { continue }
            return BluetoothRFCOMMChannelID(n)
        }
        return nil
    }
}
