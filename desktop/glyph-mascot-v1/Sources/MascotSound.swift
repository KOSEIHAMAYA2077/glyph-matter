import AVFoundation
import Foundation

/// Procedural minimal ASMR sound synthesizer using AVAudioEngine + AVAudioPlayerNode.
/// Generates soft glass/marimba/click textures cleanly in memory with zero external audio assets.
final class MascotSoundEngine {
    static let defaultSampleRate: Double = 44_100

    var enabled: Bool = true

    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let format: AVAudioFormat
    private var isStarted = false

    init() {
        self.format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Self.defaultSampleRate,
            channels: 1,
            interleaved: false
        )!
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        engine.mainMixerNode.outputVolume = 0.28
    }

    deinit {
        if isStarted {
            player.stop()
            engine.stop()
        }
    }

    /// Synthesizes a soft percussive tone with exponential decay and gentle harmonic overtone.
    /// Kept pure and deterministic so unit tests can verify sample counts and envelope bounds.
    static func synthesizeToneSamples(
        frequency: Double,
        duration: Double,
        gain: Double,
        overtoneRatio: Double = 2.0,
        overtoneMix: Double = 0.22,
        pitchSweep: Double = 1.0,
        sampleRate: Double = defaultSampleRate
    ) -> [Float] {
        let count = max(1, Int(duration * sampleRate))
        var samples = [Float](repeating: 0, count: count)
        var phase: Double = 0
        var overtonePhase: Double = 0
        let attackSamples = max(1.0, 0.0045 * sampleRate)

        for i in 0..<count {
            let progress = Double(i) / Double(count)
            let instFreq = frequency * (1.0 + (pitchSweep - 1.0) * progress)
            phase += 2.0 * .pi * instFreq / sampleRate
            overtonePhase += 2.0 * .pi * (instFreq * overtoneRatio) / sampleRate

            let attack = min(1.0, Double(i) / attackSamples)
            let decay = exp(-6.5 * progress)
            let env = attack * decay
            let wave = sin(phase) + overtoneMix * sin(overtonePhase) * exp(-10.0 * progress)
            let value = max(-1.0, min(1.0, wave * env * gain))
            samples[i] = Float(value)
        }
        return samples
    }

    /// Short crystalline marimba tap when eating characters.
    func playEat(charCount: Int = 1) {
        guard enabled else { return }
        let pentatonic: [Double] = [523.25, 587.33, 659.25, 783.99, 880.00, 1046.50]
        let base = pentatonic[abs(charCount) % pentatonic.count]
        scheduleBuffer(Self.synthesizeToneSamples(
            frequency: base,
            duration: 0.14,
            gain: 0.34,
            overtoneRatio: 2.756,
            overtoneMix: 0.18,
            pitchSweep: 1.03
        ))
    }

    /// Warm rising harmonic chord chime when morphing into a new silhouette.
    func playTransform() {
        guard enabled else { return }
        let chord: [Double] = [392.00, 493.88, 587.33, 783.99]
        let duration = 0.42
        let count = Int(duration * Self.defaultSampleRate)
        var mixed = [Float](repeating: 0, count: count)

        for (index, freq) in chord.enumerated() {
            let voice = Self.synthesizeToneSamples(
                frequency: freq,
                duration: duration,
                gain: 0.18,
                overtoneRatio: 2.0,
                overtoneMix: 0.12,
                pitchSweep: 1.01
            )
            let offset = min(count - 1, index * Int(0.032 * Self.defaultSampleRate))
            for i in offset..<count {
                let src = i - offset
                if src < voice.count {
                    mixed[i] = max(-1, min(1, mixed[i] + voice[src]))
                }
            }
        }
        scheduleBuffer(mixed)
    }

    /// Tactile droplet click when poking or waking the creature.
    func playPoke() {
        guard enabled else { return }
        scheduleBuffer(Self.synthesizeToneSamples(
            frequency: 340.0,
            duration: 0.09,
            gain: 0.30,
            overtoneRatio: 1.5,
            overtoneMix: 0.25,
            pitchSweep: 1.24
        ))
    }

    private func ensureStarted() -> Bool {
        if isStarted { return true }
        do {
            try engine.start()
            player.play()
            isStarted = true
            return true
        } catch {
            return false
        }
    }

    private func scheduleBuffer(_ samples: [Float]) {
        guard ensureStarted() else { return }
        guard let buffer = AVAudioPCMBuffer(
            pcmFormat: format,
            frameCapacity: AVAudioFrameCount(samples.count)
        ) else { return }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        if let channel = buffer.floatChannelData?[0] {
            samples.withUnsafeBufferPointer { ptr in
                if let base = ptr.baseAddress {
                    channel.update(from: base, count: samples.count)
                }
            }
        }
        player.scheduleBuffer(buffer, at: nil, options: [], completionHandler: nil)
    }
}
