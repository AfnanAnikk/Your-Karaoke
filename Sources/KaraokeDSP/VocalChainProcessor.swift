import AVFoundation
import Foundation

public enum KaraokeReverbPreset: String, CaseIterable, Codable, Identifiable, Sendable {
    case off = "Off"
    case subtleRoom = "Room"
    case karaokeHall = "Karaoke Hall"
    case warmPlate = "Warm Plate"
    case concertStage = "Stage"

    public var id: String { rawValue }

    public var factoryPreset: AVAudioUnitReverbPreset {
        switch self {
        case .off: return .smallRoom
        case .subtleRoom: return .smallRoom
        case .karaokeHall: return .mediumHall
        case .warmPlate: return .plate
        case .concertStage: return .largeHall2
        }
    }

    public var defaultWetMix: Float {
        switch self {
        case .off: return 0
        case .subtleRoom: return 14
        case .karaokeHall: return 26
        case .warmPlate: return 22
        case .concertStage: return 36
        }
    }

    public var shortDescription: String {
        switch self {
        case .off: return "Dry studio voice"
        case .subtleRoom: return "Natural intimate space"
        case .karaokeHall: return "Classic smooth karaoke glow"
        case .warmPlate: return "Silky pop vocal shimmer"
        case .concertStage: return "Big airy arena tail"
        }
    }
}

public struct VocalFXSettings: Sendable, Codable, Equatable {
    public var reverbPreset: KaraokeReverbPreset = .karaokeHall

    public var reverbMix: Float = 26.0

    public var vocalPolishEnabled: Bool = true

    public var vocalGain: Float = 1.05

    public var backingGain: Float = 0.72

    public init(
        reverbPreset: KaraokeReverbPreset = .karaokeHall,
        reverbMix: Float = 26.0,
        vocalPolishEnabled: Bool = true,
        vocalGain: Float = 1.05,
        backingGain: Float = 0.72
    ) {
        self.reverbPreset = reverbPreset
        self.reverbMix = reverbMix
        self.vocalPolishEnabled = vocalPolishEnabled
        self.vocalGain = vocalGain
        self.backingGain = backingGain
    }
}

public enum VocalChainProcessor {

    public static func configureEQ(_ eq: AVAudioUnitEQ, enabled: Bool) {
        guard eq.bands.count >= 4 else { return }

        let hpf = eq.bands[0]
        hpf.filterType = .highPass
        hpf.frequency = 85
        hpf.bandwidth = 0.7
        hpf.bypass = !enabled

        let deMud = eq.bands[1]
        deMud.filterType = .parametric
        deMud.frequency = 320
        deMud.bandwidth = 1.0
        deMud.gain = enabled ? -2.2 : 0.0
        deMud.bypass = !enabled

        let presence = eq.bands[2]
        presence.filterType = .parametric
        presence.frequency = 3200
        presence.bandwidth = 1.1
        presence.gain = enabled ? 2.5 : 0.0
        presence.bypass = !enabled

        let air = eq.bands[3]
        air.filterType = .highShelf
        air.frequency = 8500
        air.gain = enabled ? 1.8 : 0.0
        air.bypass = !enabled
    }

    public static func createGentleCompressorDescription() -> AudioComponentDescription {
        AudioComponentDescription(
            componentType: kAudioUnitType_Effect,
            componentSubType: kAudioUnitSubType_DynamicsProcessor,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )
    }

    public static func configureCompressor(_ comp: AVAudioUnitEffect, enabled: Bool) {
        let au = comp.audioUnit
        if enabled {
            AudioUnitSetParameter(au, kDynamicsProcessorParam_Threshold, kAudioUnitScope_Global, 0, -18.0, 0)
            AudioUnitSetParameter(au, kDynamicsProcessorParam_HeadRoom, kAudioUnitScope_Global, 0, 8.0, 0)
            AudioUnitSetParameter(au, kDynamicsProcessorParam_AttackTime, kAudioUnitScope_Global, 0, 0.008, 0)
            AudioUnitSetParameter(au, kDynamicsProcessorParam_ReleaseTime, kAudioUnitScope_Global, 0, 0.120, 0)
            AudioUnitSetParameter(au, kDynamicsProcessorParam_OverallGain, kAudioUnitScope_Global, 0, 2.5, 0)
            comp.bypass = false
        } else {
            AudioUnitSetParameter(au, kDynamicsProcessorParam_OverallGain, kAudioUnitScope_Global, 0, 0.0, 0)
            comp.bypass = true
        }
    }

    public static func configureReverb(_ reverb: AVAudioUnitReverb, preset: KaraokeReverbPreset, wetMix: Float) {
        if preset == .off || wetMix <= 0.01 {
            reverb.wetDryMix = 0
            reverb.bypass = true
        } else {
            reverb.loadFactoryPreset(preset.factoryPreset)
            reverb.wetDryMix = max(0, min(100, wetMix))
            reverb.bypass = false
        }
    }

    public static func renderOfflineMix(
        vocalMono: [Float],
        backingChannels: [[Float]]?,
        sampleRate: Double = AudioBufferUtils.defaultSampleRate,
        settings: VocalFXSettings,
        includeVocal: Bool = true,
        includeBacking: Bool = true
    ) throws -> [[Float]] {
        let tailSeconds = (settings.reverbPreset != .off && settings.reverbMix > 1.0 && includeVocal) ? 1.8 : 0.0
        let vocalCount = includeVocal ? vocalMono.count : 0
        let backingCount = (includeBacking ? (backingChannels?.first?.count ?? 0) : 0)
        let baseLength = max(vocalCount, backingCount)
        let totalLength = baseLength + Int(tailSeconds * sampleRate)
        guard totalLength > 0 else { return [[], []] }

        guard let stereoFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: 2,
            interleaved: false
        ) else {
            throw NSError(domain: "KaraokeDSP", code: -10, userInfo: [NSLocalizedDescriptionKey: "Failed to build stereo format"])
        }

        let engine = AVAudioEngine()
        let vocalPlayer = AVAudioPlayerNode()
        let backingPlayer = AVAudioPlayerNode()
        let eq = AVAudioUnitEQ(numberOfBands: 4)
        let compressor = AVAudioUnitEffect(audioComponentDescription: createGentleCompressorDescription())
        let reverb = AVAudioUnitReverb()
        let vocalMixer = AVAudioMixerNode()

        engine.attach(vocalPlayer)
        engine.attach(backingPlayer)
        engine.attach(eq)
        engine.attach(compressor)
        engine.attach(reverb)
        engine.attach(vocalMixer)

        engine.connect(vocalPlayer, to: eq, format: stereoFormat)
        engine.connect(eq, to: compressor, format: stereoFormat)
        engine.connect(compressor, to: reverb, format: stereoFormat)
        engine.connect(reverb, to: vocalMixer, format: stereoFormat)
        engine.connect(vocalMixer, to: engine.mainMixerNode, format: stereoFormat)

        engine.connect(backingPlayer, to: engine.mainMixerNode, format: stereoFormat)

        configureEQ(eq, enabled: settings.vocalPolishEnabled)
        configureCompressor(compressor, enabled: settings.vocalPolishEnabled)
        configureReverb(reverb, preset: settings.reverbPreset, wetMix: settings.reverbMix)
        vocalMixer.outputVolume = includeVocal ? settings.vocalGain : 0.0
        backingPlayer.volume = includeBacking ? settings.backingGain : 0.0

        let maxRenderFrames: AVAudioFrameCount = 4096
        try engine.enableManualRenderingMode(.offline, format: stereoFormat, maximumFrameCount: maxRenderFrames)
        try engine.start()

        if includeVocal, !vocalMono.isEmpty {
            let vBuf = AVAudioPCMBuffer(pcmFormat: stereoFormat, frameCapacity: AVAudioFrameCount(vocalMono.count))!
            vBuf.frameLength = AVAudioFrameCount(vocalMono.count)
            vocalMono.withUnsafeBufferPointer { src in
                vBuf.floatChannelData![0].update(from: src.baseAddress!, count: vocalMono.count)
                vBuf.floatChannelData![1].update(from: src.baseAddress!, count: vocalMono.count)
            }
            vocalPlayer.scheduleBuffer(vBuf, at: nil)
            vocalPlayer.play()
        }

        if includeBacking, let backing = backingChannels, let first = backing.first, !first.isEmpty {
            let bCount = backing.map(\.count).min() ?? first.count
            let bBuf = AVAudioPCMBuffer(pcmFormat: stereoFormat, frameCapacity: AVAudioFrameCount(bCount))!
            bBuf.frameLength = AVAudioFrameCount(bCount)
            backing[0].withUnsafeBufferPointer { srcL in
                bBuf.floatChannelData![0].update(from: srcL.baseAddress!, count: bCount)
            }
            if backing.count > 1 {
                backing[1].withUnsafeBufferPointer { srcR in
                    bBuf.floatChannelData![1].update(from: srcR.baseAddress!, count: bCount)
                }
            } else {
                backing[0].withUnsafeBufferPointer { srcL in
                    bBuf.floatChannelData![1].update(from: srcL.baseAddress!, count: bCount)
                }
            }
            backingPlayer.scheduleBuffer(bBuf, at: nil)
            backingPlayer.play()
        }

        guard let renderBuf = AVAudioPCMBuffer(pcmFormat: stereoFormat, frameCapacity: maxRenderFrames) else {
            engine.stop()
            throw NSError(domain: "KaraokeDSP", code: -11, userInfo: [NSLocalizedDescriptionKey: "Failed to allocate render buffer"])
        }

        var outL = [Float]()
        var outR = [Float]()
        outL.reserveCapacity(totalLength)
        outR.reserveCapacity(totalLength)

        var rendered = 0
        while rendered < totalLength {
            let toRender = AVAudioFrameCount(min(Int(maxRenderFrames), totalLength - rendered))
            let status = try engine.renderOffline(toRender, to: renderBuf)
            switch status {
            case .success:
                let n = Int(renderBuf.frameLength)
                if n == 0 { break }
                outL.append(contentsOf: UnsafeBufferPointer(start: renderBuf.floatChannelData![0], count: n))
                outR.append(contentsOf: UnsafeBufferPointer(start: renderBuf.floatChannelData![1], count: n))
                rendered += n
            case .insufficientDataFromInputNode:
                continue
            case .cannotDoInCurrentContext:
                continue
            case .error:
                engine.stop()
                throw NSError(domain: "KaraokeDSP", code: -12, userInfo: [NSLocalizedDescriptionKey: "Offline render failed"])
            @unknown default:
                break
            }
        }

        engine.stop()
        AudioBufferUtils.softClip(&outL)
        AudioBufferUtils.softClip(&outR)
        return [outL, outR]
    }
}
