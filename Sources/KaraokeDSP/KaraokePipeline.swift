import Foundation

public enum KaraokePipeline {
    public struct Output: Sendable {
        public let cleanVocal: [Float]
        public let sampleRate: Double
        public let echoStats: EchoCancelStats?
        public let waveform: [Float]
    }

    public static func processTake(
        rawMicURL: URL,
        referenceURL: URL?,
        outputCleanVocalURL: URL,
        echoConfig: EchoCancelConfig,
        noiseConfig: NoiseControlConfig,
        progress: ((Double, String) -> Void)? = nil
    ) throws -> Output {
        progress?(0.02, "Loading captured audio...")
        let micLoaded = try AudioBufferUtils.loadAudioFile(url: rawMicURL, forceMono: true)
        var vocal = micLoaded.channels[0]
        let sampleRate = micLoaded.sampleRate
        AudioBufferUtils.removeDC(&vocal)

        var echoStats: EchoCancelStats?
        if let refURL = referenceURL, echoConfig.enabled, FileManager.default.fileExists(atPath: refURL.path) {
            let refLoaded = try AudioBufferUtils.loadAudioFile(url: refURL, targetSampleRate: sampleRate, forceMono: true)
            let refMono = refLoaded.channels[0]
            if !refMono.isEmpty && AudioBufferUtils.rms(refMono) > 1e-4 {
                let result = EchoCanceller.process(
                    mic: vocal,
                    reference: refMono,
                    sampleRate: sampleRate,
                    config: echoConfig,
                    progress: { p, msg in progress?(0.05 + p * 0.75, msg) }
                )
                vocal = result.cleanVocal
                echoStats = result.stats
            }
        }

        if noiseConfig.denoiseEnabled && noiseConfig.denoiseStrength > 0.01 {
            progress?(0.85, "Reducing background room noise...")
            vocal = NoiseGateAndDenoise.reduceStationaryNoise(vocal, strength: noiseConfig.denoiseStrength)
        }

        if noiseConfig.gateEnabled {
            progress?(0.92, "Applying smooth noise gate...")
            vocal = NoiseGateAndDenoise.applyNoiseGate(vocal, sampleRate: sampleRate, config: noiseConfig)
        }

        AudioBufferUtils.softClip(&vocal, threshold: 0.96)
        progress?(0.97, "Saving clean vocal track...")
        try AudioBufferUtils.writeAudioFile(url: outputCleanVocalURL, channels: [vocal], sampleRate: sampleRate, asM4A: false)

        let durationSec = Double(vocal.count) / max(1.0, sampleRate)
        let targetBins = min(2400, max(240, Int(durationSec * 30.0)))
        let waveform = AudioBufferUtils.makeWaveform(samples: vocal, targetBins: targetBins)
        progress?(1.0, "Ready!")
        return Output(cleanVocal: vocal, sampleRate: sampleRate, echoStats: echoStats, waveform: waveform)
    }
}
