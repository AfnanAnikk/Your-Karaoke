import Accelerate
import Foundation

public struct NoiseControlConfig: Sendable, Codable, Equatable {

    public var denoiseEnabled: Bool = true

    public var denoiseStrength: Float = 0.45

    public var gateEnabled: Bool = true

    public var gateThresholdDB: Float = -42.0

    public var gateHysteresisDB: Float = 5.0

    public var gateFloorDB: Float = -32.0

    public var attackMs: Float = 4.0

    public var holdMs: Float = 140.0

    public var releaseMs: Float = 200.0

    public var lookaheadMs: Float = 5.0

    public init(
        denoiseEnabled: Bool = true,
        denoiseStrength: Float = 0.45,
        gateEnabled: Bool = true,
        gateThresholdDB: Float = -42.0,
        gateHysteresisDB: Float = 5.0,
        gateFloorDB: Float = -32.0,
        attackMs: Float = 4.0,
        holdMs: Float = 140.0,
        releaseMs: Float = 200.0,
        lookaheadMs: Float = 5.0
    ) {
        self.denoiseEnabled = denoiseEnabled
        self.denoiseStrength = denoiseStrength
        self.gateEnabled = gateEnabled
        self.gateThresholdDB = gateThresholdDB
        self.gateHysteresisDB = gateHysteresisDB
        self.gateFloorDB = gateFloorDB
        self.attackMs = attackMs
        self.holdMs = holdMs
        self.releaseMs = releaseMs
        self.lookaheadMs = lookaheadMs
    }
}

public enum NoiseGateAndDenoise {

    public static func reduceStationaryNoise(
        _ input: [Float],
        strength: Float = 0.45
    ) -> [Float] {
        guard strength > 0.01, input.count >= 2048 else { return input }

        let fftSize = 1024
        let hop = 256
        let half = fftSize / 2
        let fft = RealFFT(size: fftSize)

        var window = [Float](repeating: 0, count: fftSize)
        vDSP_hann_window(&window, vDSP_Length(fftSize), Int32(vDSP_HANN_NORM))
        for i in 0..<fftSize { window[i] = sqrtf(max(0, window[i])) }

        var frameBuf = [Float](repeating: 0, count: fftSize)
        var re = [Float](repeating: 0, count: half)
        var im = [Float](repeating: 0, count: half)

        let totalFrames = max(1, (input.count - fftSize) / hop + 1)
        let statStride = max(1, totalFrames / 240)
        var binSamples = Array(repeating: [Float](), count: half)
        for k in 0..<half { binSamples[k].reserveCapacity(min(260, totalFrames)) }

        var frameIdx = 0
        var pos = 0
        while pos + fftSize <= input.count {
            if frameIdx % statStride == 0 {
                for i in 0..<fftSize { frameBuf[i] = input[pos + i] * window[i] }
                fft.forward(frameBuf, outReal: &re, outImag: &im)
                binSamples[0].append(re[0] * re[0])
                for k in 1..<half {
                    binSamples[k].append(re[k] * re[k] + im[k] * im[k])
                }
            }
            frameIdx += 1
            pos += hop
        }

        var noisePSD = [Float](repeating: 1e-8, count: half)
        for k in 0..<half {
            var arr = binSamples[k]
            guard !arr.isEmpty else { continue }
            arr.sort()
            let idx = min(arr.count - 1, Int(Double(arr.count) * 0.15))
            noisePSD[k] = max(1e-10, arr[idx] * 1.4)
        }

        var smoothNoise = noisePSD
        for k in 1..<(half - 1) {
            smoothNoise[k] = 0.25 * noisePSD[k - 1] + 0.5 * noisePSD[k] + 0.25 * noisePSD[k + 1]
        }

        var output = [Float](repeating: 0, count: input.count)
        var norm = [Float](repeating: 0, count: input.count)
        var prevGain = [Float](repeating: 1.0, count: half)
        var gain = [Float](repeating: 1.0, count: half)
        var outFrame = [Float](repeating: 0, count: fftSize)

        let overSub: Float = 0.6 + 1.8 * strength
        let floor = AudioBufferUtils.dbToLinear(-10.0 - 16.0 * strength)

        pos = 0
        while pos + fftSize <= input.count {
            for i in 0..<fftSize { frameBuf[i] = input[pos + i] * window[i] }
            fft.forward(frameBuf, outReal: &re, outImag: &im)

            for k in 0..<half {
                let sigP = k == 0 ? (re[0] * re[0]) : (re[k] * re[k] + im[k] * im[k])
                let postSNR = max(0, (sigP - overSub * smoothNoise[k]) / max(1e-10, sigP))
                let rawG = max(floor, min(1.0, sqrtf(postSNR)))
                let alpha: Float = rawG > prevGain[k] ? 0.30 : 0.78
                gain[k] = alpha * prevGain[k] + (1.0 - alpha) * rawG
            }

            for k in 1..<(half - 1) {
                let sg = 0.2 * gain[k - 1] + 0.6 * gain[k] + 0.2 * gain[k + 1]
                prevGain[k] = sg
                re[k] *= sg
                im[k] *= sg
            }
            re[0] *= gain[0]
            im[0] *= gain[half - 1]
            prevGain[0] = gain[0]
            prevGain[half - 1] = gain[half - 1]

            fft.inverse(real: re, imag: im, output: &outFrame)
            for i in 0..<fftSize {
                let w = window[i]
                output[pos + i] += outFrame[i] * w
                norm[pos + i] += w * w
            }
            pos += hop
        }

        for i in 0..<input.count {
            if norm[i] > 1e-4 {
                output[i] /= norm[i]
            } else {
                output[i] = input[i]
            }
        }
        return output
    }

    public static func applyNoiseGate(
        _ input: [Float],
        sampleRate: Double = AudioBufferUtils.defaultSampleRate,
        config: NoiseControlConfig
    ) -> [Float] {
        guard config.gateEnabled, !input.isEmpty else { return input }

        let openThresh = AudioBufferUtils.dbToLinear(config.gateThresholdDB)
        let closeThresh = AudioBufferUtils.dbToLinear(config.gateThresholdDB - max(1.0, config.gateHysteresisDB))
        let floorGain = AudioBufferUtils.dbToLinear(config.gateFloorDB)

        let attackCoeff = expf(-1.0 / max(1.0, Float(sampleRate) * config.attackMs / 1000.0))
        let releaseCoeff = expf(-1.0 / max(1.0, Float(sampleRate) * config.releaseMs / 1000.0))
        let holdSamples = max(0, Int(sampleRate * Double(config.holdMs) / 1000.0))
        let lookahead = max(0, min(input.count - 1, Int(sampleRate * Double(config.lookaheadMs) / 1000.0)))

        let envCoeff = expf(-1.0 / max(1.0, Float(sampleRate) * 0.005))
        var envSq: Float = 0
        var isOpen = false
        var holdCounter = 0
        var currentGain = floorGain

        var output = [Float](repeating: 0, count: input.count)
        input.withUnsafeBufferPointer { src in
            output.withUnsafeMutableBufferPointer { dst in
                for i in 0..<input.count {

                    let detIdx = min(input.count - 1, i + lookahead)
                    let det = src[detIdx]
                    envSq = envCoeff * envSq + (1.0 - envCoeff) * (det * det)
                    let env = sqrtf(envSq)

                    if env >= openThresh {
                        isOpen = true
                        holdCounter = holdSamples
                    } else if env < closeThresh {
                        if holdCounter > 0 {
                            holdCounter -= 1
                        } else {
                            isOpen = false
                        }
                    }

                    let targetGain: Float = isOpen ? 1.0 : floorGain
                    if targetGain > currentGain {
                        currentGain = attackCoeff * currentGain + (1.0 - attackCoeff) * targetGain
                    } else {
                        currentGain = releaseCoeff * currentGain + (1.0 - releaseCoeff) * targetGain
                    }

                    dst[i] = src[i] * currentGain
                }
            }
        }
        return output
    }
}

public final class RealtimeNoiseGate {
    private var envSq: Float = 0
    private var currentGain: Float = 1.0
    private var holdCounter: Int = 0
    public private(set) var isGateOpen: Bool = false

    private let sampleRate: Double

    public init(sampleRate: Double = AudioBufferUtils.defaultSampleRate) {
        self.sampleRate = sampleRate
    }

    public func processBlock(
        _ buffer: UnsafeMutablePointer<Float>,
        frameCount: Int,
        enabled: Bool,
        thresholdDB: Float,
        floorDB: Float = -32.0
    ) {
        guard enabled else {
            isGateOpen = true
            currentGain = 1.0
            return
        }
        let openThresh = AudioBufferUtils.dbToLinear(thresholdDB)
        let closeThresh = AudioBufferUtils.dbToLinear(thresholdDB - 5.0)
        let floorGain = AudioBufferUtils.dbToLinear(floorDB)
        let attackCoeff = expf(-1.0 / max(1.0, Float(sampleRate) * 0.004))
        let releaseCoeff = expf(-1.0 / max(1.0, Float(sampleRate) * 0.180))
        let envCoeff = expf(-1.0 / max(1.0, Float(sampleRate) * 0.005))
        let holdSamples = Int(sampleRate * 0.12)

        for i in 0..<frameCount {
            let x = buffer[i]
            envSq = envCoeff * envSq + (1.0 - envCoeff) * (x * x)
            let env = sqrtf(envSq)
            if env >= openThresh {
                isGateOpen = true
                holdCounter = holdSamples
            } else if env < closeThresh {
                if holdCounter > 0 {
                    holdCounter -= 1
                } else {
                    isGateOpen = false
                }
            }
            let target: Float = isGateOpen ? 1.0 : floorGain
            let coeff = target > currentGain ? attackCoeff : releaseCoeff
            currentGain = coeff * currentGain + (1.0 - coeff) * target
            buffer[i] = x * currentGain
        }
    }
}
