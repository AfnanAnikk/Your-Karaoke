import Foundation
import XCTest
@testable import KaraokeDSP

final class AudioDSPTests: XCTestCase {
    private let sampleRate: Double = 48_000.0

    private struct SeededRNG {
        var state: UInt64
        init(_ seed: UInt64) { self.state = seed }
        mutating func nextFloat() -> Float {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            let v = Double((state >> 33) & 0x7fffffff) / Double(0x7fffffff)
            return Float(v * 2.0 - 1.0)
        }
    }

    private func makeBackingTrack(durationSeconds: Double, seed: UInt64 = 42) -> [Float] {
        let n = Int(sampleRate * durationSeconds)
        var rng = SeededRNG(seed)
        var out = [Float](repeating: 0, count: n)
        let chords: [[Double]] = [
            [130.81, 164.81, 196.00, 261.63, 329.63],
            [110.00, 130.81, 164.81, 220.00, 261.63],
            [174.61, 220.00, 261.63, 349.23, 440.00],
            [196.00, 246.94, 293.66, 392.00, 493.88]
        ]
        var lp: Float = 0
        for i in 0..<n {
            let t = Double(i) / sampleRate
            let chordIdx = Int(t / 1.5) % chords.count
            let freqs = chords[chordIdx]
            var s: Float = 0
            for (fi, f) in freqs.enumerated() {
                s += 0.08 * sinf(Float(2.0 * .pi * f * t))
                s += 0.03 * sinf(Float(2.0 * .pi * f * 2.0 * t + Double(fi)))
            }

            let beatPhase = t.truncatingRemainder(dividingBy: 0.5)
            let kick = expf(Float(-beatPhase * 28.0)) * sinf(Float(2.0 * .pi * (55.0 + 70.0 * exp(-beatPhase * 30.0)) * beatPhase))
            let noise = rng.nextFloat()
            lp = 0.72 * lp + 0.28 * noise
            let hat = expf(Float(-t.truncatingRemainder(dividingBy: 0.25) * 45.0)) * (noise - lp) * 0.28
            out[i] = max(-0.95, min(0.95, s + 0.22 * kick + hat + 0.04 * lp))
        }
        return out
    }

    private func makeVocal(durationSeconds: Double) -> [Float] {
        let n = Int(sampleRate * durationSeconds)
        var out = [Float](repeating: 0, count: n)
        let notes: [Double] = [261.63, 293.66, 329.63, 392.00, 349.23, 329.63]
        for i in 0..<n {
            let t = Double(i) / sampleRate

            let cycle = t.truncatingRemainder(dividingBy: 2.0)
            guard cycle >= 0.4 && cycle < 1.6 else { continue }
            let envIn = min(1.0, (cycle - 0.4) / 0.06)
            let envOut = min(1.0, (1.6 - cycle) / 0.08)
            let env = Float(envIn * envOut)
            let note = notes[Int(t / 1.0) % notes.count]
            let vibrato = 1.0 + 0.012 * sin(2.0 * .pi * 5.6 * t)
            let f = note * vibrato
            var v: Float = 0
            v += 0.26 * sinf(Float(2.0 * .pi * f * t))
            v += 0.14 * sinf(Float(2.0 * .pi * 2.0 * f * t))
            v += 0.08 * sinf(Float(2.0 * .pi * 3.0 * f * t))
            v += 0.04 * sinf(Float(2.0 * .pi * 4.0 * f * t))
            out[i] = v * env
        }
        return out
    }

    private func simulateRoomEcho(
        reference: [Float],
        delaySamples: Int,
        driftPPM: Double = 0.0,
        nonlinearDistortion: Float = 0.0
    ) -> [Float] {
        let shifted = AudioBufferUtils.shiftWithDrift(
            reference: reference,
            outputCount: reference.count,
            baseOffsetSamples: Double(delaySamples),
            driftSamplesPerSample: driftPPM / 1_000_000.0
        )

        var rng = SeededRNG(99)
        let rirLen = Int(sampleRate * 0.070)
        var rir = [Float](repeating: 0, count: rirLen)
        rir[0] = 0.42
        if rirLen > 450 { rir[450] = -0.18 }
        if rirLen > 920 { rir[920] = 0.12 }
        if rirLen > 1650 { rir[1650] = -0.075 }
        for k in 100..<rirLen {
            let decay = expf(-Float(k) / Float(sampleRate * 0.018))
            rir[k] += rng.nextFloat() * 0.015 * decay
        }

        var echo = [Float](repeating: 0, count: shifted.count)
        let taps = (0..<rirLen).compactMap { idx -> (Int, Float)? in
            let v = rir[idx]
            return abs(v) > 1e-4 ? (idx, v) : nil
        }
        shifted.withUnsafeBufferPointer { src in
            echo.withUnsafeMutableBufferPointer { dst in
                for (delay, gain) in taps {
                    if delay >= shifted.count { continue }
                    let count = shifted.count - delay
                    for i in 0..<count {
                        dst[i + delay] += src[i] * gain
                    }
                }
            }
        }

        if nonlinearDistortion > 0 {
            let amt = nonlinearDistortion
            for i in echo.indices {
                let x = echo[i]
                echo[i] = x - amt * x * x * x
            }
        }
        return echo
    }

    func testRealFFTRoundTrip() {
        let n = 1024
        let fft = RealFFT(size: n)
        var rng = SeededRNG(1)
        let input = (0..<n).map { _ in rng.nextFloat() }
        var re = [Float](repeating: 0, count: n / 2)
        var im = [Float](repeating: 0, count: n / 2)
        var output = [Float](repeating: 0, count: n)

        fft.forward(input, outReal: &re, outImag: &im)
        fft.inverse(real: re, imag: im, output: &output)

        var maxErr: Float = 0
        for i in 0..<n {
            maxErr = max(maxErr, abs(input[i] - output[i]))
        }
        XCTAssertLessThan(maxErr, 1e-5, "FFT round-trip error too large: \(maxErr)")
    }

    func testGCCPHATDelayDetectionAndDriftTracking() {
        let ref = makeBackingTrack(durationSeconds: 12.0)
        let trueDelay = 4560
        let trueDriftPPM = 85.0
        let echo = simulateRoomEcho(reference: ref, delaySamples: trueDelay, driftPPM: trueDriftPPM)
        let vocal = makeVocal(durationSeconds: 12.0)
        let mic = zip(echo, vocal).map { $0 + $1 }

        let alignment = EchoAligner.align(mic: mic, reference: ref, sampleRate: sampleRate)
        print("Alignment: delay=\(alignment.delaySamples) (true \(trueDelay)), drift=\(alignment.driftPPM) ppm (true \(trueDriftPPM)), PSR=\(alignment.confidencePSR)")

        XCTAssertTrue(alignment.isDetected)
        XCTAssertGreaterThan(alignment.confidencePSR, 8.0)
        XCTAssertEqual(alignment.delaySamples, Double(trueDelay), accuracy: 12.0)
        XCTAssertEqual(alignment.driftPPM, trueDriftPPM, accuracy: 20.0)
    }

    func testEchoCancellerPureEchoAchievesHighERLE() {
        let ref = makeBackingTrack(durationSeconds: 8.0)
        let trueDelay = 3840
        let echo = simulateRoomEcho(reference: ref, delaySamples: trueDelay, nonlinearDistortion: 0.15)

        let result = EchoCanceller.process(
            mic: echo,
            reference: ref,
            sampleRate: sampleRate,
            config: EchoCancelConfig(enabled: true, residualSuppressionStrength: 0.78)
        )
        print("Pure Echo Stats: linearERLE=\(result.stats.linearERLEdB) dB, totalERLE=\(result.stats.totalERLEdB) dB, time=\(result.stats.processingTimeMs) ms")

        XCTAssertTrue(result.stats.wasApplied)
        XCTAssertGreaterThan(result.stats.linearERLEdB, 14.0, "Linear PBFDAF should achieve strong echo reduction")
        XCTAssertGreaterThan(result.stats.totalERLEdB, 20.0, "Total echo reduction with post-filter should exceed 20 dB")
    }

    func testEchoCancellerWithSingingPreservesVocalAndCancelsGaps() {
        let ref = makeBackingTrack(durationSeconds: 10.0)
        let trueDelay = 5280
        let echo = simulateRoomEcho(reference: ref, delaySamples: trueDelay, nonlinearDistortion: 0.1)
        let vocal = makeVocal(durationSeconds: 10.0)
        let mic = zip(echo, vocal).map { $0 + $1 }

        let result = EchoCanceller.process(
            mic: mic,
            reference: ref,
            sampleRate: sampleRate,
            config: EchoCancelConfig(enabled: true, residualSuppressionStrength: 0.75)
        )

        var rawPauseE: Double = 0
        var cleanPauseE: Double = 0
        var rawSingE: Double = 0
        var cleanSingE: Double = 0
        var refSingE: Double = 0
        for i in 0..<mic.count {
            let t = Double(i) / sampleRate
            let cycle = t.truncatingRemainder(dividingBy: 2.0)
            if cycle >= 1.72 && cycle < 1.96 {
                rawPauseE += Double(mic[i] * mic[i])
                cleanPauseE += Double(result.cleanVocal[i] * result.cleanVocal[i])
            } else if cycle >= 0.55 && cycle < 1.45 {
                rawSingE += Double(vocal[i] * vocal[i])
                cleanSingE += Double(result.cleanVocal[i] * result.cleanVocal[i])
                refSingE += Double(echo[i] * echo[i])
            }
        }
        let pauseERLE = 10.0 * log10(rawPauseE / max(1e-12, cleanPauseE))
        let vocalRetentionDB = 10.0 * log10(cleanSingE / max(1e-12, rawSingE))
        print("Singing test: pauseERLE=\(pauseERLE) dB, vocalRetention=\(vocalRetentionDB) dB, linearERLE=\(result.stats.linearERLEdB) dB")

        XCTAssertTrue(result.stats.wasApplied)
        XCTAssertGreaterThan(pauseERLE, 18.0, "Echo during pauses between lyrics should be cancelled by >18 dB")
        XCTAssertGreaterThan(vocalRetentionDB, -3.0, "Singing vocal energy should be strongly preserved")
        XCTAssertLessThan(vocalRetentionDB, 3.5, "Singing vocal energy should not contain runaway echo")
    }

    func testNoiseGateAttenuatesQuietNoiseAndKeepsVoice() {
        let n = Int(sampleRate * 3.0)
        var rng = SeededRNG(7)
        var signal = [Float](repeating: 0, count: n)
        for i in 0..<n {
            let t = Double(i) / sampleRate
            let noise = rng.nextFloat() * 0.002
            let voice: Float = (t >= 1.0 && t < 2.0) ? (0.25 * sinf(Float(2.0 * .pi * 330.0 * t))) : 0
            signal[i] = noise + voice
        }

        let gated = NoiseGateAndDenoise.applyNoiseGate(
            signal,
            sampleRate: sampleRate,
            config: NoiseControlConfig(gateEnabled: true, gateThresholdDB: -40.0, gateFloorDB: -30.0)
        )

        let rawQuietRMS = AudioBufferUtils.rms(signal[0..<Int(sampleRate * 0.6)])
        let gatedQuietRMS = AudioBufferUtils.rms(gated[0..<Int(sampleRate * 0.6)])
        let rawVoiceRMS = AudioBufferUtils.rms(signal[Int(sampleRate * 1.2)..<Int(sampleRate * 1.8)])
        let gatedVoiceRMS = AudioBufferUtils.rms(gated[Int(sampleRate * 1.2)..<Int(sampleRate * 1.8)])

        let quietReductionDB = AudioBufferUtils.linearToDB(gatedQuietRMS / max(1e-9, rawQuietRMS))
        let voiceDeltaDB = AudioBufferUtils.linearToDB(gatedVoiceRMS / max(1e-9, rawVoiceRMS))
        print("Noise Gate: quietReduction=\(quietReductionDB) dB, voiceDelta=\(voiceDeltaDB) dB")

        XCTAssertLessThan(quietReductionDB, -20.0, "Noise gate should strongly attenuate quiet gaps")
        XCTAssertGreaterThan(voiceDeltaDB, -0.5, "Noise gate should preserve active singing untouched")
    }

    func testOfflineVocalChainRenderWithReverb() throws {
        let vocal = makeVocal(durationSeconds: 2.0)
        let backing = makeBackingTrack(durationSeconds: 2.0)
        let rendered = try VocalChainProcessor.renderOfflineMix(
            vocalMono: vocal,
            backingChannels: [backing, backing],
            sampleRate: sampleRate,
            settings: VocalFXSettings(reverbPreset: .karaokeHall, reverbMix: 28.0, vocalPolishEnabled: true),
            includeVocal: true,
            includeBacking: true
        )
        XCTAssertEqual(rendered.count, 2)
        XCTAssertGreaterThan(rendered[0].count, vocal.count, "Reverb tail should extend output beyond dry track length")
        XCTAssertGreaterThan(AudioBufferUtils.rms(rendered[0]), 0.01)
    }

    func testCleanHeadphoneRecordingSkipsEchoCancellation() {

        let ref = makeBackingTrack(durationSeconds: 6.0, seed: 123)
        let vocal = makeVocal(durationSeconds: 6.0)
        let result = EchoCanceller.process(mic: vocal, reference: ref, sampleRate: sampleRate)
        print("No-bleed PSR=\(result.stats.alignment.confidencePSR), wasApplied=\(result.stats.wasApplied)")
        XCTAssertFalse(result.stats.wasApplied, "Clean headphone recordings should never be degraded by AEC")
    }
}
