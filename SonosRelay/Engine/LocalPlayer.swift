import AVFoundation
import Foundation
import Synchronization

/// Lecture sur les haut-parleurs du Mac.
nonisolated final class LocalPlayer {
    private let engine = AVAudioEngine()
    private let node = AVAudioPlayerNode()
    private let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 44100, channels: 2, interleaved: false)!
    private let lock = NSLock()
    private var enabled = true
    /// Atomique : les callbacks de fin de buffer ne doivent jamais prendre `lock`, car `node.stop()`
    /// (appelé sous `lock`) attend la fin de ces callbacks — sinon interblocage.
    private let queued = Atomic<Int>(0)
    private var wired = false

    var isEnabled: Bool {
        get { lock.withLock { enabled } }
        set { lock.withLock { enabled = newValue }; if !newValue { flush() } }
    }

    func setVolume(db: Float) {
        // AirPlay : -144 = muet, de -30 dB à 0 dB sinon.
        let gain: Float = db <= -144 ? 0 : max(0, min(1, (db + 30) / 30))
        node.volume = gain
    }

    func enqueue(_ pcm: Data) {
        guard isEnabled else { return }
        let frames = pcm.count / 4
        guard frames > 0, let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)) else { return }
        buf.frameLength = AVAudioFrameCount(frames)
        let l = buf.floatChannelData![0], r = buf.floatChannelData![1]
        pcm.withUnsafeBytes { raw in
            let s = raw.bindMemory(to: Int16.self)
            for i in 0..<frames {
                l[i] = Float(Int16(littleEndian: s[2 * i])) / 32768
                r[i] = Float(Int16(littleEndian: s[2 * i + 1])) / 32768
            }
        }
        lock.lock(); defer { lock.unlock() }
        if !wired {
            engine.attach(node)
            engine.connect(node, to: engine.mainMixerNode, format: format)
            wired = true
        }
        if !engine.isRunning { try? engine.start() }
        node.scheduleBuffer(buf) { [weak self] in
            self?.queued.subtract(1, ordering: .relaxed)
        }
        let pending = queued.add(1, ordering: .relaxed).newValue
        // Petite réserve avant de démarrer, pour absorber la gigue réseau.
        if !node.isPlaying, pending >= 24 { node.play() }
    }

    func flush() {
        lock.lock(); defer { lock.unlock() }
        guard wired else { return }
        node.stop()
        queued.store(0, ordering: .relaxed)
    }

    func stop() {
        flush()
        lock.withLock { if engine.isRunning { engine.stop() } }
    }
}
