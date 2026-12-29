import AVFoundation
import AudioToolbox
import CoreAudio
import SwiftUI

/// Talk on phone calls through this Mac's speaker and microphone, over Tandem's own encrypted link.
/// (Not Bluetooth: current macOS refuses call sound for apps.) The phone's side is done by its call helper.
final class CallAudio: ObservableObject {
    enum State: Equatable { case off, connecting, talking, failed(String) }
    @Published private(set) var state = State.off
    @Published private(set) var muted = false
    private weak var phone: Phone?
    private var limit: DispatchWorkItem?, began = Date()
    private let voice = VoiceEngine()

    /// Silences the phone's own microphone meanwhile, so the room it is in isn't heard.
    static var muteRoom: Bool { Settings.d.object(forKey: "muteRoom") as? Bool ?? true }
    static var wanted: Bool { Settings.d.object(forKey: "callsHere") as? Bool ?? true }

    func talkHere(_ p: Phone, test: Bool = false) {
        guard p.canVoice else { state = .failed("The call helper isn't running on the phone. See Settings, Calls."); return }
        guard state != .connecting, state != .talking else { return }
        phone = p; muted = false; state = .connecting
        AVCaptureDevice.requestAccess(for: .audio) { ok in DispatchQueue.main.async {
            guard self.state == .connecting else { return }
            guard ok else { return self.fail("Allow Tandem to use the microphone in System Settings, Privacy & Security.") }
            p.send("voice", ["on": true, "mute": Self.muteRoom, "test": test])
            let w = DispatchWorkItem { if self.state == .connecting { self.fail("The phone didn't pass on the call's sound.") } }
            self.limit = w; DispatchQueue.main.asyncAfter(deadline: .now() + 25, execute: w)
        } }
    }

    /// The phone's answer.
    func heard(from p: Phone, _ s: String, _ why: String) {
        guard p === phone else { return }
        log.info("call sound: phone says \(s, privacy: .public) \(why, privacy: .public)")
        if s == "talking", state == .connecting {
            limit?.cancel()
            do { try voice.start { [weak p] in p?.link?.sendCall($0) }; state = .talking; began = Date() } catch { fail("This Mac's microphone or speaker couldn't start: \(error.localizedDescription)") }
        } else if s == "failed" { fail("The phone couldn't pass on the call's sound: \(why)") }
    }
    /// Straight from the link, off the main thread.
    func feed(_ d: Data) { voice.play(d) }

    func talkOnPhone() { end(.off) }
    func callEnded() { if state != .off { end(.off) } }
    func mute(_ on: Bool) { muted = on; voice.muted = on }
    func roomChanged() { if state == .talking { phone?.send("voice", ["on": true, "change": true, "mute": Self.muteRoom]) } }

    private func fail(_ why: String) { log.error("call sound: \(why, privacy: .public)"); end(.failed(why)) }
    private func end(_ s: State) {
        limit?.cancel(); let c = voice.stop(); if c.played + c.sent > 0 { log.info("call sound: \(Int(Date().timeIntervalSince(self.began))) s, played \(c.played), sent \(c.sent), skipped \(c.late) ms, average delay \(c.delay) ms, gaps \(c.gaps), peak in \(c.peakIn) out \(c.peakOut)") }
        phone?.send("voice", ["on": false]); muted = false; state = s
    }

    // MARK: trial without a call

    @Published private(set) var trial = ""
    func tryOut(_ p: Phone) {
        guard state != .connecting, state != .talking, p.call == nil else { return }
        trial = "Checking…"; talkHere(p, test: true); watchTrial(p, 16)
    }
    private func watchTrial(_ p: Phone, _ left: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [self] in
            if p.call != nil { trial = ""; return }          // a real call came in
            if case .failed(let why) = state { trial = why; state = .off; return }
            let c = voice.counts
            if state == .talking, c.played > 200, c.sent > 200 { trial = "Works both ways"; return end(.off) }
            if left > 0 { return watchTrial(p, left - 1) }
            trial = c.played <= 200 ? "No sound arrived from the phone" : "No sound came from this Mac's microphone"; end(.off)
        }
    }
}

/// Sound waiting to be played. Holds only as much as the Wi-Fi's unevenness needs, and gives back any extra delay within a second.
private final class Waiting {
    private var lock = os_unfair_lock(), buf: [Float] = [], filling = true
    private static let ms = 16                            // samples
    private var target = 30 * ms, low = Int.max, taken = 0, calm = 0, sum = 0.0, looks = 0.0
    private(set) var skipped = 0, gaps = 0
    /// Average delay in ms.
    var delay: Int { os_unfair_lock_lock(&lock); defer { os_unfair_lock_unlock(&lock) }; return looks > 0 ? Int(sum / looks) / Self.ms : 0 }
    func add(_ x: [Float]) {
        os_unfair_lock_lock(&lock); defer { os_unfair_lock_unlock(&lock) }
        buf += x
        if buf.count > target + 120 * Self.ms { drop(buf.count - target) }
    }
    func take(_ n: Int, into p: UnsafeMutablePointer<Float>) {
        os_unfair_lock_lock(&lock); defer { os_unfair_lock_unlock(&lock) }
        if filling, buf.count >= target { filling = false; low = .max; taken = 0 }
        let k = filling ? 0 : min(n, buf.count)
        for i in 0..<k { p[i] = buf[i] }
        for i in k..<n { p[i] = 0 }
        buf.removeFirst(k)
        guard !filling else { return }
        sum += Double(buf.count); looks += 1
        if k < n { filling = true; gaps += 1; calm = 0; target = min(target + 10 * Self.ms, 100 * Self.ms); return }      // uneven Wi-Fi: hold a little more
        low = min(low, buf.count); taken += n
        guard taken >= 1000 * Self.ms else { return }
        // Whatever was never needed in the last second is only delay.
        let spare = low - target / 2
        if spare > 5 * Self.ms { drop(spare) }
        calm += 1; if calm >= 4 { calm = 0; target = max(target - 5 * Self.ms, 20 * Self.ms) }
        low = .max; taken = 0
    }
    /// Cuts out `n` samples, blending over the cut so it doesn't click.
    private func drop(_ n: Int) {
        let f = min(80, buf.count - n); guard n > 0, f > 0 else { return }
        for i in 0..<f { let t = Float(i) / Float(f); buf[n + i] = buf[i] * (1 - t) + buf[n + i] * t }
        buf.removeFirst(n); skipped += n
    }
    func clear() { os_unfair_lock_lock(&lock); buf = []; filling = true; target = 30 * Self.ms; low = .max; taken = 0; calm = 0; sum = 0; looks = 0; skipped = 0; gaps = 0; os_unfair_lock_unlock(&lock) }
}

/// 16 kHz mono both ways through macOS's voice unit, whose echo canceller keeps the other side from hearing itself.
final class VoiceEngine {
    struct Counts { var played = 0, sent = 0, late = 0, delay = 0, gaps = 0; var peakIn: Float = 0, peakOut: Float = 0 }
    static let rate = 16_000.0
    private let q = DispatchQueue(label: "tandem.voice", qos: .userInteractive)
    private let waiting = Waiting()
    private var unit: AudioUnit?, plain: AVAudioEngine?
    private var send: (Data) -> Void = { _ in }
    private var tally = Counts(), quiet = false, running = false, rest: [Int16] = []
    private var micBuffer = [Float](repeating: 0, count: 8192)      // only touched by the sound thread
    var muted: Bool { get { q.sync { quiet } } set { q.async { self.quiet = newValue } } }
    var counts: Counts { q.sync { var c = tally; c.late = waiting.skipped / 16; c.delay = waiting.delay; c.gaps = waiting.gaps; return c } }

    init() {
        // Follow the Mac to newly connected headphones.
        for sel in [kAudioHardwarePropertyDefaultInputDevice, kAudioHardwarePropertyDefaultOutputDevice] {
            var a = AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &a, q) { [weak self] _, _ in self?.deviceChanged() }
        }
    }

    func start(_ send: @escaping (Data) -> Void) throws { try q.sync { self.send = send; tally = Counts(); quiet = false; rest = []; waiting.clear(); try open(); running = true } }
    @discardableResult func stop() -> Counts { let c = counts; q.sync { running = false; close(); tally = Counts(); waiting.clear() }; return c }

    private var again: DispatchWorkItem?
    private func deviceChanged() {
        guard running else { return }
        again?.cancel(); let w = DispatchWorkItem { [weak self] in guard let self, self.running else { return }; self.close(); do { try self.open() } catch { log.error("call sound: new device failed \(error.localizedDescription)") } }
        again = w; q.asyncAfter(deadline: .now() + 0.4, execute: w)
    }

    private func open() throws {
        do { try openVoice(); log.info("call sound: echo cancelling on") }
        catch { log.error("call sound: voice unit \((error as NSError).domain, privacy: .public) \((error as NSError).code)"); close(); try openPlain(); log.info("call sound: echo cancelling off") }
    }
    private func close() {
        if let u = unit { AudioOutputUnitStop(u); AudioUnitUninitialize(u); AudioComponentInstanceDispose(u) }; unit = nil
        plain?.inputNode.removeTap(onBus: 0); plain?.stop(); plain = nil
    }

    private func openVoice() throws {
        func ok(_ s: OSStatus, _ what: String) throws { if s != noErr { throw NSError(domain: what, code: Int(s)) } }
        var d = AudioComponentDescription(componentType: kAudioUnitType_Output, componentSubType: kAudioUnitSubType_VoiceProcessingIO, componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
        guard let c = AudioComponentFindNext(nil, &d) else { throw LinkError("no voice unit") }
        try ok(AudioComponentInstanceNew(c, &unit), "create"); let u = unit!
        var f = AudioStreamBasicDescription(mSampleRate: Self.rate, mFormatID: kAudioFormatLinearPCM, mFormatFlags: kAudioFormatFlagsNativeFloatPacked | kAudioFormatFlagIsNonInterleaved, mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: 1, mBitsPerChannel: 32, mReserved: 0)
        let size = UInt32(MemoryLayout.size(ofValue: f)), me = Unmanaged.passUnretained(self).toOpaque(), cb = UInt32(MemoryLayout<AURenderCallbackStruct>.size)
        try ok(AudioUnitSetProperty(u, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &f, size), "speaker format")
        try ok(AudioUnitSetProperty(u, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, &f, size), "microphone format")
        var out = AURenderCallbackStruct(inputProc: { me, _, _, _, n, list in
            guard let list else { return noErr }
            let v = Unmanaged<VoiceEngine>.fromOpaque(me).takeUnretainedValue()
            for b in UnsafeMutableAudioBufferListPointer(list) { if let p = b.mData { v.waiting.take(Int(n), into: p.assumingMemoryBound(to: Float.self)) } }
            return noErr
        }, inputProcRefCon: me)
        try ok(AudioUnitSetProperty(u, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &out, cb), "speaker")
        var mic = AURenderCallbackStruct(inputProc: { me, flags, time, _, n, _ in Unmanaged<VoiceEngine>.fromOpaque(me).takeUnretainedValue().micReady(flags, time, n) }, inputProcRefCon: me)
        try ok(AudioUnitSetProperty(u, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0, &mic, cb), "microphone")
        var duck = AUVoiceIOOtherAudioDuckingConfiguration(mEnableAdvancedDucking: false, mDuckingLevel: .min)
        AudioUnitSetProperty(u, kAUVoiceIOProperty_OtherAudioDuckingConfiguration, kAudioUnitScope_Global, 0, &duck, UInt32(MemoryLayout.size(ofValue: duck)))
        try ok(AudioUnitInitialize(u), "initialise"); try ok(AudioOutputUnitStart(u), "start")
    }
    private func micReady(_ flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>, _ time: UnsafePointer<AudioTimeStamp>, _ n: UInt32) -> OSStatus {
        guard let u = unit, Int(n) <= micBuffer.count else { return noErr }
        let r = micBuffer.withUnsafeMutableBytes { p -> OSStatus in
            var l = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 1, mDataByteSize: n * 4, mData: p.baseAddress))
            return AudioUnitRender(u, flags, time, 1, n, &l)
        }
        if r == noErr { let x = Array(micBuffer[0..<Int(n)]); q.async { self.spoke(x) } }
        return r
    }

    /// For Macs where the voice unit won't start. Best with headphones.
    private func openPlain() throws {
        let e = AVAudioEngine(), fmt = AVAudioFormat(standardFormatWithSampleRate: Self.rate, channels: 1)!, f = e.inputNode.outputFormat(forBus: 0)
        guard f.sampleRate > 0, f.channelCount > 0, let mono = AVAudioFormat(standardFormatWithSampleRate: f.sampleRate, channels: 1), let conv = AVAudioConverter(from: mono, to: fmt) else { throw LinkError("no microphone found") }
        let src = AVAudioSourceNode(format: fmt) { [waiting] _, _, n, list in
            for b in UnsafeMutableAudioBufferListPointer(list) { if let p = b.mData { waiting.take(Int(n), into: p.assumingMemoryBound(to: Float.self)) } }
            return noErr
        }
        e.attach(src); e.connect(src, to: e.mainMixerNode, format: fmt)
        e.inputNode.installTap(onBus: 0, bufferSize: 1024, format: f) { [weak self] b, _ in
            guard let self, let p = b.floatChannelData, let one = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: b.frameLength),
                  let out = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(Double(b.frameLength) * Self.rate / f.sampleRate) + 32) else { return }
            one.frameLength = b.frameLength; memcpy(one.floatChannelData![0], p[0], Int(b.frameLength) * 4)
            var given = false
            conv.convert(to: out, error: nil) { _, s in if given { s.pointee = .noDataNow; return nil }; given = true; s.pointee = .haveData; return one }
            let x = Array(UnsafeBufferPointer(start: out.floatChannelData![0], count: Int(out.frameLength))); self.q.async { self.spoke(x) }
        }
        e.prepare(); try e.start(); plain = e
    }

    private func spoke(_ x: [Float]) {
        guard running else { return }
        for v in x { let c = quiet ? 0 : max(-1, min(1, v)); tally.peakOut = max(tally.peakOut, abs(c)); rest.append(Int16(c * 32767)) }
        while rest.count >= 160 { rest[0..<160].withUnsafeBufferPointer { send(Data(buffer: $0)) }; rest.removeFirst(160); tally.sent += 1 }      // 10 ms each
    }

    func play(_ d: Data) {
        q.async { [self] in
            guard running else { return }
            let x = d.withUnsafeBytes { p in (0..<d.count / 2).map { Float(p.loadUnaligned(fromByteOffset: $0 * 2, as: Int16.self)) / 32768 } }
            tally.peakIn = max(tally.peakIn, x.lazy.map(abs).max() ?? 0); tally.played += 1; waiting.add(x)
        }
    }
}
