import AVFoundation

/// Mechanical keyboard sounds for the on-screen keyboard, synthesized at launch (no sound
/// files): a short switch click followed by the low "thock" of the cap bottoming out, a
/// lighter click on release, a deeper sound with stabilizer rattle for the space bar, and a
/// small detent tick for the volume knob. Several voices play at once so fast typing overlaps
/// naturally. Plays even with the silent switch on (like a real keyboard, the click is the
/// point), mixes with other audio, and can be turned off in the session menu.
@MainActor
final class KeySounds {
    enum Kind: Hashable {
        case down, up, big, space, spaceUp, tick

        fileprivate var seed: UInt64 {
            switch self {
            case .down: 1
            case .up: 2
            case .big: 3
            case .space: 4
            case .spaceUp: 5
            case .tick: 6
            }
        }
    }

    static let shared = KeySounds()
    static let enabledKey = "laptop.keySounds"

    var enabled: Bool { UserDefaults.standard.object(forKey: Self.enabledKey) as? Bool ?? true }
    /// Silenced while Dictate is listening, so the clicks aren't picked up by the microphone (and
    /// the audio session it is recording with is left alone).
    var muted = false

    private let engine = AVAudioEngine()
    private let format: AVAudioFormat
    private var voices: [AVAudioPlayerNode] = []
    private var nextVoice = 0
    private var buffers: [Kind: [AVAudioPCMBuffer]] = [:]
    private var sessionReady = false

    private init() {
        format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        for _ in 0..<10 {
            let voice = AVAudioPlayerNode()
            engine.attach(voice)
            engine.connect(voice, to: engine.mainMixerNode, format: format)
            voices.append(voice)
        }
        engine.mainMixerNode.outputVolume = 1
        for kind in [Kind.down, .up, .big, .space, .spaceUp, .tick] {
            buffers[kind] = (0..<4).compactMap { makeBuffer(Self.synthesize(kind, variant: $0)) }
        }
    }

    func play(_ kind: Kind) {
        guard enabled, !muted, let choices = buffers[kind], let buffer = choices.randomElement() else { return }
        guard ensureRunning() else { return }
        let voice = voices[nextVoice]
        nextVoice = (nextVoice + 1) % voices.count
        voice.stop()
        voice.volume = Float.random(in: 0.82...1.0)
        voice.scheduleBuffer(buffer, at: nil, options: [], completionHandler: nil)
        voice.play()
    }

    /// Starts the audio engine ahead of the first key press, so that press isn't delayed.
    func prepare() {
        if enabled, !muted { _ = ensureRunning() }
    }

    private func ensureRunning() -> Bool {
        if !sessionReady {
            let session = AVAudioSession.sharedInstance()
            do {
                try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            } catch {
                ml_log_line("Key sounds: audio session category failed: \(error.localizedDescription)")
            }
            try? session.setPreferredIOBufferDuration(0.005)
            try? session.setActive(true)
            sessionReady = true
        }
        if !engine.isRunning {
            engine.prepare()
            do { try engine.start() } catch {
                ml_log_line("Key sounds: audio engine failed to start: \(error.localizedDescription)")
                return false
            }
        }
        return true
    }

    private func makeBuffer(_ samples: [Float]) -> AVAudioPCMBuffer? {
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
              let channel = buffer.floatChannelData?[0] else { return nil }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        for (i, s) in samples.enumerated() { channel[i] = s }
        return buffer
    }

    // MARK: Synthesis

    /// Small deterministic noise source, so every launch sounds the same.
    private struct Noise {
        var state: UInt64
        mutating func next() -> Double {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Double(Int64(bitPattern: state >> 11) & 0xFFFFF) / Double(0xFFFFF) * 2 - 1
        }
    }

    private struct Recipe {
        var length: Double          // seconds
        var clickGain: Double       // noise transient of the switch
        var clickDecay: Double
        var ping: Double            // bright resonance of the switch housing
        var pingGain: Double
        var pingDecay: Double
        var body: Double            // keycap resonance ("thock")
        var bodyGain: Double
        var bodyDecay: Double
        var thump: Double           // low thud of bottoming out
        var thumpGain: Double
        var thumpDecay: Double
        var bottomOut: Double       // delay of the second, bottom-out transient
        var bottomGain: Double
        var rattle: Double          // stabilizer wire, for long keys
    }

    private static func recipe(for kind: Kind) -> Recipe {
        switch kind {
        case .down:
            Recipe(length: 0.085, clickGain: 0.55, clickDecay: 0.0011, ping: 2600, pingGain: 0.22, pingDecay: 0.005,
                   body: 540, bodyGain: 0.55, bodyDecay: 0.016, thump: 170, thumpGain: 0.32, thumpDecay: 0.022,
                   bottomOut: 0.0045, bottomGain: 0.42, rattle: 0)
        case .big:
            Recipe(length: 0.1, clickGain: 0.55, clickDecay: 0.0012, ping: 2200, pingGain: 0.2, pingDecay: 0.006,
                   body: 430, bodyGain: 0.62, bodyDecay: 0.02, thump: 140, thumpGain: 0.38, thumpDecay: 0.028,
                   bottomOut: 0.005, bottomGain: 0.45, rattle: 0.08)
        case .space:
            Recipe(length: 0.13, clickGain: 0.5, clickDecay: 0.0014, ping: 1900, pingGain: 0.16, pingDecay: 0.007,
                   body: 300, bodyGain: 0.7, bodyDecay: 0.03, thump: 115, thumpGain: 0.45, thumpDecay: 0.04,
                   bottomOut: 0.006, bottomGain: 0.5, rattle: 0.14)
        case .up:
            Recipe(length: 0.045, clickGain: 0.3, clickDecay: 0.0008, ping: 3100, pingGain: 0.14, pingDecay: 0.0035,
                   body: 720, bodyGain: 0.22, bodyDecay: 0.009, thump: 0, thumpGain: 0, thumpDecay: 0.01,
                   bottomOut: 0, bottomGain: 0, rattle: 0)
        case .spaceUp:
            Recipe(length: 0.07, clickGain: 0.28, clickDecay: 0.001, ping: 2400, pingGain: 0.1, pingDecay: 0.004,
                   body: 380, bodyGain: 0.3, bodyDecay: 0.015, thump: 0, thumpGain: 0, thumpDecay: 0.01,
                   bottomOut: 0, bottomGain: 0, rattle: 0.08)
        case .tick:
            Recipe(length: 0.02, clickGain: 0.35, clickDecay: 0.0005, ping: 4200, pingGain: 0.18, pingDecay: 0.0018,
                   body: 0, bodyGain: 0, bodyDecay: 0.01, thump: 0, thumpGain: 0, thumpDecay: 0.01,
                   bottomOut: 0, bottomGain: 0, rattle: 0)
        }
    }

    static func synthesize(_ kind: Kind, variant: Int, sampleRate: Double = 48_000) -> [Float] {
        let rc = recipe(for: kind)
        var noise = Noise(state: 0x9E37_79B9_7F4A_7C15 &+ UInt64(variant) &* 0x1000_0000_01B3 &+ kind.seed &* 0x5851_F42D)
        // Each variant is slightly detuned so repeated keys don't sound identical.
        let detune = 1 + (Double(variant) - 1.5) * 0.035
        let n = Int(rc.length * sampleRate)
        var out = [Double](repeating: 0, count: n)
        var previousNoise = 0.0
        for i in 0..<n {
            let t = Double(i) / sampleRate
            let raw = noise.next()
            let hiss = raw - previousNoise        // first difference: brighter, click-like noise
            previousNoise = raw
            var s = hiss * rc.clickGain * exp(-t / rc.clickDecay)
            if rc.bottomGain > 0, t >= rc.bottomOut {
                let tb = t - rc.bottomOut
                s += hiss * rc.bottomGain * exp(-tb / (rc.clickDecay * 1.6))
            }
            if rc.pingGain > 0 { s += sin(2 * .pi * rc.ping * detune * t) * rc.pingGain * exp(-t / rc.pingDecay) }
            if rc.bodyGain > 0 {
                let tb = max(0, t - rc.bottomOut * 0.6)
                s += sin(2 * .pi * rc.body * detune * tb) * rc.bodyGain * exp(-tb / rc.bodyDecay)
            }
            if rc.thumpGain > 0 {
                let tb = max(0, t - rc.bottomOut)
                s += sin(2 * .pi * rc.thump * tb) * rc.thumpGain * exp(-tb / rc.thumpDecay) * (t >= rc.bottomOut ? 1 : 0)
            }
            if rc.rattle > 0, t > 0.008 {
                let tr = t - 0.008
                s += (sin(2 * .pi * 1750 * tr) * 0.6 + raw * 0.4) * rc.rattle * exp(-tr / 0.018)
            }
            out[i] = s
        }
        // Short fade-out and normalize to a comfortable peak.
        let fade = min(n, Int(0.004 * sampleRate))
        for i in 0..<fade { out[n - 1 - i] *= Double(i) / Double(fade) }
        let peak = out.map(abs).max() ?? 1
        let gain = peak > 0 ? 0.95 / peak : 1
        return out.map { Float($0 * gain) }
    }
}
