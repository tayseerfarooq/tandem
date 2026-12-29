import AVFoundation
import AppKit

/// Shows the phone's H.264 stream with no added delay.
final class VideoLayer {
    let layer = AVSampleBufferDisplayLayer()
    var needsKeyframe: () -> Void = {}
    private var sps = Data(), pps = Data(), format: CMVideoFormatDescription?
    private var waiting = true, lastAsk = Date.distantPast
    private(set) var frames = 0

    init() { layer.videoGravity = .resizeAspect; layer.backgroundColor = NSColor.black.cgColor }

    func expectNew() { waiting = true }

    /// Annex B in (start codes), length-prefixed out.
    func feed(_ d: Data) {
        var body = Data(), key = false
        for nal in Self.split(d) {
            switch nal.first.map({ $0 & 0x1f }) {
            case 7: if nal != sps { sps = nal; format = nil }
            case 8: if nal != pps { pps = nal; format = nil }
            case .some(let t):
                if t == 5 { key = true }
                var n = UInt32(nal.count).bigEndian
                body.append(Data(bytes: &n, count: 4)); body.append(nal)
            case nil: break
            }
        }
        if format == nil, !sps.isEmpty, !pps.isEmpty { format = Self.describe(sps, pps) }
        guard !body.isEmpty else { return }
        if layer.sampleBufferRenderer.status == .failed { layer.sampleBufferRenderer.flush(); waiting = true }
        if waiting && !key {
            if Date().timeIntervalSince(lastAsk) > 0.5 { lastAsk = Date(); needsKeyframe() }
            return
        }
        guard let format else { return }
        waiting = false
        var block: CMBlockBuffer?, sample: CMSampleBuffer?
        let len = body.count
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: len, blockAllocator: nil, customBlockSource: nil,
                                                 offsetToData: 0, dataLength: len, flags: 0, blockBufferOut: &block) == noErr, let block else { return }
        _ = body.withUnsafeBytes { CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: len) }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()), decodeTimeStamp: .invalid), size = len
        guard CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                        sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample) == noErr, let sample else { return }
        if let a = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true) as? [NSMutableDictionary] { a.first?[kCMSampleAttachmentKey_DisplayImmediately] = true }
        layer.sampleBufferRenderer.enqueue(sample); frames += 1
    }

    static func split(_ d: Data) -> [Data] {
        d.withUnsafeBytes { (p: UnsafeRawBufferPointer) -> [Data] in
            var out: [Data] = [], start = -1, i = 0
            let n = p.count
            while i + 2 < n {
                if p[i + 2] > 1 { i += 3; continue }
                if p[i] == 0, p[i + 1] == 0, p[i + 2] == 1 {
                    if start >= 0 { out.append(Data(p[start..<(i > start && p[i - 1] == 0 ? i - 1 : i)])) }
                    start = i + 3; i += 3
                } else { i += 1 }
            }
            if start >= 0, start < n { out.append(Data(p[start..<n])) }
            return out
        }
    }

    private static func describe(_ sps: Data, _ pps: Data) -> CMVideoFormatDescription? {
        var f: CMVideoFormatDescription?
        sps.withUnsafeBytes { s in pps.withUnsafeBytes { p in
            let ptrs = [s.bindMemory(to: UInt8.self).baseAddress!, p.bindMemory(to: UInt8.self).baseAddress!], sizes = [sps.count, pps.count]
            _ = CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: nil, parameterSetCount: 2, parameterSetPointers: ptrs, parameterSetSizes: sizes,
                                                                    nalUnitHeaderLength: 4, formatDescriptionOut: &f)
        } }
        return f
    }
}

/// Plays the phone's 48 kHz stereo sound.
final class SoundOut {
    private let engine = AVAudioEngine(), node = AVAudioPlayerNode()
    private let fmt = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
    private let q = DispatchQueue(label: "tandem.sound", qos: .userInteractive)
    private var queued = 0, ready = false
    private(set) var chunks = 0
    var muted = false { didSet { let m = muted; q.async { if self.ready { self.node.volume = m ? 0 : 1 } } } }

    func feed(_ d: Data) {
        q.async { [self] in
            if !ready { engine.attach(node); engine.connect(node, to: engine.mainMixerNode, format: fmt); ready = true; node.volume = muted ? 0 : 1 }
            if !engine.isRunning { queued = 0; guard (try? engine.start()) != nil else { return } }
            if !node.isPlaying { node.play() }
            guard queued < 10 else { return }          // more than 200 ms behind: skip
            let n = d.count / 4
            guard n > 0, let b = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(n)) else { return }
            b.frameLength = AVAudioFrameCount(n)
            d.withUnsafeBytes { p in
                let s = p.bindMemory(to: Int16.self)
                for i in 0..<n { b.floatChannelData![0][i] = Float(s[2 * i]) / 32768; b.floatChannelData![1][i] = Float(s[2 * i + 1]) / 32768 }
            }
            queued += 1; chunks += 1
            node.scheduleBuffer(b) { self.q.async { self.queued = max(0, self.queued - 1) } }
        }
    }
    func stop() { q.async { if self.ready { self.node.stop(); self.engine.stop(); self.queued = 0 } } }
}
