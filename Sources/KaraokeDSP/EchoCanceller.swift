import Accelerate
import Foundation

public struct EchoCancelStats: Sendable, Codable, Equatable {
    public let alignment: EchoAlignmentResult

    public let linearERLEdB: Double

    public let totalERLEdB: Double

    public let measuredFraction: Double

    public let wasApplied: Bool

    public let processingTimeMs: Double
}

public struct EchoCancelConfig: Sendable, Codable, Equatable {

    public var enabled: Bool = true

    public var residualSuppressionStrength: Float = 0.78

    public var tailLengthMs: Double = 180.0

    public var preMarginMs: Double = 8.0

    public var minMatchConfidencePSR: Double = 7.5

    public init(
        enabled: Bool = true,
        residualSuppressionStrength: Float = 0.78,
        tailLengthMs: Double = 180.0,
        preMarginMs: Double = 8.0,
        minMatchConfidencePSR: Double = 7.5
    ) {
        self.enabled = enabled
        self.residualSuppressionStrength = residualSuppressionStrength
        self.tailLengthMs = tailLengthMs
        self.preMarginMs = preMarginMs
        self.minMatchConfidencePSR = minMatchConfidencePSR
    }
}

public enum EchoCanceller {

    public static func process(
        mic: [Float],
        reference: [Float],
        sampleRate: Double = AudioBufferUtils.defaultSampleRate,
        config: EchoCancelConfig = EchoCancelConfig(),
        maxDelaySeconds: Double? = nil,
        progress: ((Double, String) -> Void)? = nil
    ) -> (cleanVocal: [Float], linearResidual: [Float], estimatedEcho: [Float], stats: EchoCancelStats) {
        let startTime = CFAbsoluteTimeGetCurrent()

        guard config.enabled, !mic.isEmpty, !reference.isEmpty else {
            let emptyAlign = EchoAlignmentResult(
                delaySamples: 0, delayMs: 0, driftPPM: 0,
                driftSamplesPerSample: 0, confidencePSR: 0, isDetected: false, matchedWindows: 0
            )
            return (
                mic, mic, [Float](repeating: 0, count: mic.count),
                EchoCancelStats(
                    alignment: emptyAlign,
                    linearERLEdB: 0,
                    totalERLEdB: 0,
                    measuredFraction: 0,
                    wasApplied: false,
                    processingTimeMs: 0
                )
            )
        }

        progress?(0.05, "Recognizing backing track in recording...")

        let alignment = EchoAligner.align(
            mic: mic,
            reference: reference,
            sampleRate: sampleRate,
            maxDelaySeconds: maxDelaySeconds
        )

        guard alignment.isDetected && alignment.confidencePSR >= config.minMatchConfidencePSR else {
            let elapsed = (CFAbsoluteTimeGetCurrent() - startTime) * 1000.0
            return (
                mic, mic, [Float](repeating: 0, count: mic.count),
                EchoCancelStats(
                    alignment: alignment,
                    linearERLEdB: 0,
                    totalERLEdB: 0,
                    measuredFraction: 0,
                    wasApplied: false,
                    processingTimeMs: elapsed
                )
            )
        }

        progress?(0.20, "Aligning track (\(String(format: "%.1f", alignment.delayMs)) ms delay)...")

        let preMarginSamples = (config.preMarginMs / 1000.0) * sampleRate
        let alignedRef = AudioBufferUtils.shiftWithDrift(
            reference: reference,
            outputCount: mic.count,
            baseOffsetSamples: alignment.delaySamples - preMarginSamples,
            driftSamplesPerSample: alignment.driftSamplesPerSample
        )

        let blockSize = 512
        let tailSamples = max(blockSize * 4, Int((config.tailLengthMs / 1000.0) * sampleRate))
        let numPartitions = max(4, min(32, (tailSamples + blockSize - 1) / blockSize))

        progress?(0.35, "Learning room echo profile (pass 1/2)...")
        let pbfdaf = PBFDAF(blockSize: blockSize, numPartitions: numPartitions)

        let pass1 = pbfdaf.runPass(
            mic: mic,
            ref: alignedRef,
            stepSize: 0.45,
            leakage: 0.9998,
            adapt: true,
            isSecondPass: false,
            progressBase: 0.35,
            progressSpan: 0.25,
            progress: progress
        )

        progress?(0.60, "Cancelling acoustic echo (pass 2/2)...")
        let pass2 = pbfdaf.runPass(
            mic: mic,
            ref: alignedRef,
            stepSize: 0.14,
            leakage: 0.99995,
            adapt: true,
            isSecondPass: true,
            progressBase: 0.60,
            progressSpan: 0.20,
            progress: progress
        )

        let linearResidual = pass2.residual
        let estimatedEcho = pass2.echoEstimate
        _ = pass1

        let linearERLE = measureERLE(mic: mic, residual: linearResidual, ref: alignedRef, blockSize: blockSize)

        let finalClean: [Float]
        if config.residualSuppressionStrength > 0.01 {
            progress?(0.82, "Cleaning residual speaker echo...")
            finalClean = ResidualEchoSuppressor.suppress(
                residual: linearResidual,
                estimatedEcho: estimatedEcho,
                alignedRef: alignedRef,
                strength: max(0, min(1, config.residualSuppressionStrength))
            )
        } else {
            finalClean = linearResidual
        }

        let totalERLE = measureERLE(mic: mic, residual: finalClean, ref: alignedRef, blockSize: blockSize)
        let measuredFraction = measureActiveFraction(ref: alignedRef, blockSize: blockSize)
        let elapsed = (CFAbsoluteTimeGetCurrent() - startTime) * 1000.0

        progress?(0.95, "Echo cancellation complete")

        let stats = EchoCancelStats(
            alignment: alignment,
            linearERLEdB: linearERLE.erleDB,
            totalERLEdB: totalERLE.erleDB,
            measuredFraction: measuredFraction,
            wasApplied: true,
            processingTimeMs: elapsed
        )
        return (finalClean, linearResidual, estimatedEcho, stats)
    }

    private static func measureERLE(
        mic: [Float],
        residual: [Float],
        ref: [Float],
        blockSize: Int
    ) -> (erleDB: Double, sampleCount: Int) {
        let numBlocks = min(mic.count, min(residual.count, ref.count)) / blockSize
        guard numBlocks > 2 else { return (0, 0) }

        var blockRatios: [Double] = []
        var totalMicE: Double = 0
        var totalResE: Double = 0

        for b in 0..<numBlocks {
            let start = b * blockSize
            let end = start + blockSize
            let rRMS = AudioBufferUtils.rms(ref[start..<end])
            guard rRMS > 0.008 else { continue }
            var mE: Float = 0
            var eE: Float = 0
            mic.withUnsafeBufferPointer { mp in
                vDSP_svesq(mp.baseAddress! + start, 1, &mE, vDSP_Length(blockSize))
            }
            residual.withUnsafeBufferPointer { ep in
                vDSP_svesq(ep.baseAddress! + start, 1, &eE, vDSP_Length(blockSize))
            }
            if mE > 1e-6 {
                totalMicE += Double(mE)
                totalResE += Double(eE)
                let db = 10.0 * log10(Double(mE) / max(1e-12, Double(eE)))
                blockRatios.append(db)
            }
        }

        guard !blockRatios.isEmpty else { return (0, 0) }

        let overallDB = 10.0 * log10(max(1e-12, totalMicE) / max(1e-12, totalResE))
        blockRatios.sort()
        let p75 = blockRatios[min(blockRatios.count - 1, Int(Double(blockRatios.count) * 0.75))]
        return (max(0, max(overallDB, p75 * 0.8 + overallDB * 0.2)), blockRatios.count)
    }

    private static func measureActiveFraction(ref: [Float], blockSize: Int) -> Double {
        let numBlocks = ref.count / blockSize
        guard numBlocks > 0 else { return 0 }
        var active = 0
        for b in 0..<numBlocks {
            let start = b * blockSize
            if AudioBufferUtils.rms(ref[start..<(start + blockSize)]) > 0.008 {
                active += 1
            }
        }
        return Double(active) / Double(numBlocks)
    }
}

final class PBFDAF {
    let blockSize: Int
    let fftSize: Int
    let halfSize: Int
    let numPartitions: Int
    private let fft: RealFFT

    var wRe: [[Float]]
    var wIm: [[Float]]

    private var xRe: [[Float]]
    private var xIm: [[Float]]

    private var psd: [Float]

    private var prevRef: [Float]

    private var refFrame: [Float]
    private var yRe: [Float]
    private var yIm: [Float]
    private var yTime: [Float]
    private var ePad: [Float]
    private var eRe: [Float]
    private var eIm: [Float]
    private var gRe: [Float]
    private var gIm: [Float]
    private var gTime: [Float]

    init(blockSize: Int = 512, numPartitions: Int = 18) {
        self.blockSize = blockSize
        self.fftSize = blockSize * 2
        self.halfSize = blockSize
        self.numPartitions = numPartitions
        self.fft = RealFFT(size: fftSize)

        self.wRe = Array(repeating: [Float](repeating: 0, count: halfSize), count: numPartitions)
        self.wIm = Array(repeating: [Float](repeating: 0, count: halfSize), count: numPartitions)
        self.xRe = Array(repeating: [Float](repeating: 0, count: halfSize), count: numPartitions)
        self.xIm = Array(repeating: [Float](repeating: 0, count: halfSize), count: numPartitions)
        self.psd = [Float](repeating: 1e-4, count: halfSize)
        self.prevRef = [Float](repeating: 0, count: blockSize)

        self.refFrame = [Float](repeating: 0, count: fftSize)
        self.yRe = [Float](repeating: 0, count: halfSize)
        self.yIm = [Float](repeating: 0, count: halfSize)
        self.yTime = [Float](repeating: 0, count: fftSize)
        self.ePad = [Float](repeating: 0, count: fftSize)
        self.eRe = [Float](repeating: 0, count: halfSize)
        self.eIm = [Float](repeating: 0, count: halfSize)
        self.gRe = [Float](repeating: 0, count: halfSize)
        self.gIm = [Float](repeating: 0, count: halfSize)
        self.gTime = [Float](repeating: 0, count: fftSize)
    }

    private func resetDelayLine() {
        for p in 0..<numPartitions {
            for k in 0..<halfSize {
                xRe[p][k] = 0
                xIm[p][k] = 0
            }
        }
        for i in 0..<blockSize { prevRef[i] = 0 }
        for k in 0..<halfSize { psd[k] = 1e-4 }
    }

    func runPass(
        mic: [Float],
        ref: [Float],
        stepSize: Float,
        leakage: Float,
        adapt: Bool,
        isSecondPass: Bool,
        progressBase: Double,
        progressSpan: Double,
        progress: ((Double, String) -> Void)?
    ) -> (residual: [Float], echoEstimate: [Float]) {
        let totalSamples = mic.count
        var residual = [Float](repeating: 0, count: totalSamples)
        var echoEst = [Float](repeating: 0, count: totalSamples)

        resetDelayLine()

        let numBlocks = (totalSamples + blockSize - 1) / blockSize
        var head = 0

        var smoothMicE: Float = 1e-5
        var smoothRefE: Float = 1e-5
        var smoothErrE: Float = 1e-5
        var smoothEstE: Float = 1e-5

        var baselineGainRatio: Float = 1.0
        var hasBaselineGain = false
        let psdSmooth: Float = 0.88
        let oneMinusPsd = 1.0 - psdSmooth

        let progressStride = max(1, numBlocks / 20)

        for b in 0..<numBlocks {
            let start = b * blockSize
            let count = min(blockSize, totalSamples - start)

            for i in 0..<blockSize {
                refFrame[i] = prevRef[i]
            }
            for i in 0..<count {
                let v = i + start < ref.count ? ref[start + i] : 0
                refFrame[blockSize + i] = v
                prevRef[i] = v
            }
            if count < blockSize {
                for i in count..<blockSize {
                    refFrame[blockSize + i] = 0
                    prevRef[i] = 0
                }
            }

            head = (head - 1 + numPartitions) % numPartitions
            fft.forward(refFrame, outReal: &xRe[head], outImag: &xIm[head])

            yRe.withUnsafeMutableBufferPointer { yr in
                yIm.withUnsafeMutableBufferPointer { yi in
                    memset(yr.baseAddress!, 0, halfSize * MemoryLayout<Float>.size)
                    memset(yi.baseAddress!, 0, halfSize * MemoryLayout<Float>.size)
                    for p in 0..<numPartitions {
                        let xIdx = (head + p) % numPartitions
                        xRe[xIdx].withUnsafeBufferPointer { xr in
                            xIm[xIdx].withUnsafeBufferPointer { xi in
                                wRe[p].withUnsafeBufferPointer { wr in
                                    wIm[p].withUnsafeBufferPointer { wi in
                                        yr[0] += wr[0] * xr[0]
                                        yi[0] += wi[0] * xi[0]
                                        for k in 1..<halfSize {
                                            let wkr = wr[k], wki = wi[k]
                                            let xkr = xr[k], xki = xi[k]
                                            yr[k] += wkr * xkr - wki * xki
                                            yi[k] += wkr * xki + wki * xkr
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }

            fft.inverse(real: yRe, imag: yIm, output: &yTime)

            var micE: Float = 0
            var refE: Float = 0
            var errE: Float = 0
            var estE: Float = 0

            for i in 0..<count {
                let d = mic[start + i]
                let r = refFrame[blockSize + i]
                let y = yTime[blockSize + i]
                let e = d - y
                residual[start + i] = e
                echoEst[start + i] = y
                ePad[blockSize + i] = e

                micE += d * d
                refE += r * r
                errE += e * e
                estE += y * y
            }
            for i in 0..<blockSize { ePad[i] = 0 }
            if count < blockSize {
                for i in count..<blockSize { ePad[blockSize + i] = 0 }
            }

            micE /= Float(max(1, count))
            refE /= Float(max(1, count))
            errE /= Float(max(1, count))
            estE /= Float(max(1, count))

            smoothMicE = 0.85 * smoothMicE + 0.15 * micE
            smoothRefE = 0.85 * smoothRefE + 0.15 * refE
            smoothErrE = 0.85 * smoothErrE + 0.15 * errE
            smoothEstE = 0.85 * smoothEstE + 0.15 * estE

            var totalRefPower: Float = 0
            for k in 0..<halfSize {
                var pSum: Float = 0
                for p in 0..<numPartitions {
                    let xIdx = (head + p) % numPartitions
                    let r = xRe[xIdx][k]
                    let im = xIm[xIdx][k]
                    if k == 0 {

                        pSum += r * r
                    } else {
                        pSum += r * r + im * im
                    }
                }
                psd[k] = psdSmooth * psd[k] + oneMinusPsd * pSum
                totalRefPower += pSum
            }

            if adapt && refE > 2e-5 && totalRefPower > 1e-4 {

                let curGainRatio = sqrtf(micE / max(1e-8, refE))
                if !hasBaselineGain {
                    baselineGainRatio = curGainRatio
                    hasBaselineGain = true
                } else if curGainRatio < baselineGainRatio {
                    baselineGainRatio = 0.90 * baselineGainRatio + 0.10 * curGainRatio
                } else {
                    baselineGainRatio = 0.999 * baselineGainRatio + 0.001 * curGainRatio
                }

                var dtScale: Float = 1.0
                if isSecondPass {

                    let estVsErr = smoothEstE / max(1e-8, smoothErrE)
                    let micVsEst = smoothMicE / max(1e-8, smoothEstE)
                    if micVsEst > 2.2 || estVsErr < 0.8 {
                        dtScale = 0.08
                    }
                } else {

                    let ratioToBaseline = curGainRatio / max(1e-4, baselineGainRatio)
                    if ratioToBaseline > 2.5 {
                        dtScale = max(0.05, 1.0 / (ratioToBaseline * ratioToBaseline * 0.25))
                    }
                }

                fft.forward(ePad, outReal: &eRe, outImag: &eIm)

                let blockMu = stepSize * dtScale
                let meanPSD = max(1e-4, psd.reduce(0, +) / Float(halfSize))
                let regFloor = meanPSD * 0.015

                var normERe = [Float](repeating: 0, count: halfSize)
                var normEIm = [Float](repeating: 0, count: halfSize)

                var nyqPSD: Float = regFloor
                for p in 0..<numPartitions {
                    let xIdx = (head + p) % numPartitions
                    nyqPSD += xIm[xIdx][0] * xIm[xIdx][0]
                }

                normERe[0] = blockMu * eRe[0] / (psd[0] + regFloor)
                normEIm[0] = blockMu * eIm[0] / nyqPSD

                for k in 1..<halfSize {
                    let denom = psd[k] + regFloor
                    let er = eRe[k]
                    let ei = eIm[k]

                    if isSecondPass {
                        let eMag = sqrtf(er * er + ei * ei)
                        let yMag = sqrtf(yRe[k] * yRe[k] + yIm[k] * yIm[k])
                        let cap = max(yMag * 1.5, 1e-3)
                        let clipScale = eMag > cap ? (cap / eMag) : 1.0
                        normERe[k] = blockMu * (er * clipScale) / denom
                        normEIm[k] = blockMu * (ei * clipScale) / denom
                    } else {
                        normERe[k] = blockMu * er / denom
                        normEIm[k] = blockMu * ei / denom
                    }
                }

                let doConstrain = isSecondPass ? (b % 2 == 0) : true
                for p in 0..<numPartitions {
                    let xIdx = (head + p) % numPartitions
                    let xr = xRe[xIdx]
                    let xi = xIm[xIdx]

                    gRe[0] = xr[0] * normERe[0]
                    gIm[0] = xi[0] * normEIm[0]
                    for k in 1..<halfSize {
                        gRe[k] = xr[k] * normERe[k] + xi[k] * normEIm[k]
                        gIm[k] = xr[k] * normEIm[k] - xi[k] * normERe[k]
                    }

                    for k in 0..<halfSize {
                        wRe[p][k] = leakage * wRe[p][k] + gRe[k]
                        wIm[p][k] = leakage * wIm[p][k] + gIm[k]
                    }

                    if doConstrain {
                        fft.inverse(real: wRe[p], imag: wIm[p], output: &gTime)
                        for i in blockSize..<fftSize { gTime[i] = 0 }
                        fft.forward(gTime, outReal: &wRe[p], outImag: &wIm[p])
                    }
                }
            }

            if b % progressStride == 0 {
                progress?(progressBase + progressSpan * Double(b) / Double(max(1, numBlocks)),
                          isSecondPass ? "Cancelling acoustic echo (pass 2/2)..." : "Learning room echo profile (pass 1/2)...")
            }
        }

        for p in 0..<numPartitions {
            fft.inverse(real: wRe[p], imag: wIm[p], output: &gTime)
            for i in blockSize..<fftSize { gTime[i] = 0 }
            fft.forward(gTime, outReal: &wRe[p], outImag: &wIm[p])
        }

        return (residual, echoEst)
    }
}

public enum ResidualEchoSuppressor {
    public static func suppress(
        residual: [Float],
        estimatedEcho: [Float],
        alignedRef: [Float],
        strength: Float = 0.78
    ) -> [Float] {
        let count = residual.count
        let fftSize = 1024
        let hop = 256
        let half = fftSize / 2
        guard count >= fftSize else { return residual }

        let fft = RealFFT(size: fftSize)

        var window = [Float](repeating: 0, count: fftSize)
        vDSP_hann_window(&window, vDSP_Length(fftSize), Int32(vDSP_HANN_NORM))
        for i in 0..<fftSize {
            window[i] = sqrtf(max(0, window[i]))
        }

        var output = [Float](repeating: 0, count: count)
        var norm = [Float](repeating: 0, count: count)

        var smoothResPSD = [Float](repeating: 1e-8, count: half)
        var smoothEchoPSD = [Float](repeating: 1e-8, count: half)
        var prevGain = [Float](repeating: 1.0, count: half)

        var leakFactor = [Float](repeating: 0.12 + 0.25 * strength, count: half)
        var crossXYRe = [Float](repeating: 0, count: half)
        var crossXYIm = [Float](repeating: 0, count: half)

        var eFrame = [Float](repeating: 0, count: fftSize)
        var yFrame = [Float](repeating: 0, count: fftSize)
        var eRe = [Float](repeating: 0, count: half)
        var eIm = [Float](repeating: 0, count: half)
        var yRe = [Float](repeating: 0, count: half)
        var yIm = [Float](repeating: 0, count: half)
        var outFrame = [Float](repeating: 0, count: fftSize)
        var gain = [Float](repeating: 1.0, count: half)

        let gainFloor = AudioBufferUtils.dbToLinear(-18.0 - 18.0 * strength)
        let overSub: Float = 0.8 + 1.6 * strength

        var pos = 0
        while pos + fftSize <= count {
            for i in 0..<fftSize {
                let w = window[i]
                eFrame[i] = residual[pos + i] * w
                yFrame[i] = (pos + i < estimatedEcho.count ? estimatedEcho[pos + i] : 0) * w
            }

            fft.forward(eFrame, outReal: &eRe, outImag: &eIm)
            fft.forward(yFrame, outReal: &yRe, outImag: &yIm)

            let psdAlpha: Float = 0.72
            let cohAlpha: Float = 0.90
            for k in 0..<half {
                let eP = k == 0 ? (eRe[0] * eRe[0]) : (eRe[k] * eRe[k] + eIm[k] * eIm[k])
                let yP = k == 0 ? (yRe[0] * yRe[0]) : (yRe[k] * yRe[k] + yIm[k] * yIm[k])

                smoothResPSD[k] = psdAlpha * smoothResPSD[k] + (1.0 - psdAlpha) * eP
                smoothEchoPSD[k] = psdAlpha * smoothEchoPSD[k] + (1.0 - psdAlpha) * yP

                let cRe = k == 0 ? (eRe[0] * yRe[0]) : (eRe[k] * yRe[k] + eIm[k] * yIm[k])
                let cIm = k == 0 ? 0 : (eIm[k] * yRe[k] - eRe[k] * yIm[k])
                crossXYRe[k] = cohAlpha * crossXYRe[k] + (1.0 - cohAlpha) * cRe
                crossXYIm[k] = cohAlpha * crossXYIm[k] + (1.0 - cohAlpha) * cIm

                let denom = smoothResPSD[k] * smoothEchoPSD[k] + 1e-10
                let coh2 = min(1.0, (crossXYRe[k] * crossXYRe[k] + crossXYIm[k] * crossXYIm[k]) / denom)

                let measuredLeak = sqrtf(coh2 * smoothResPSD[k] / max(1e-8, smoothEchoPSD[k]))
                let baseLeak: Float = 0.08 + 0.14 * strength
                let targetLeak = min(1.0, max(baseLeak, measuredLeak * 1.15))
                leakFactor[k] = 0.94 * leakFactor[k] + 0.06 * targetLeak
            }

            for k in 0..<half {
                var nlEchoP: Float = 0
                if k >= 4 {
                    nlEchoP += 0.015 * strength * smoothEchoPSD[k / 2]
                }
                if k >= 6 {
                    nlEchoP += 0.008 * strength * smoothEchoPSD[k / 3]
                }

                let estResEchoP = overSub * (leakFactor[k] * smoothEchoPSD[k] + nlEchoP)
                let resP = max(1e-10, smoothResPSD[k])

                let postSNR = max(0, (resP - estResEchoP) / resP)
                let rawG = max(gainFloor, min(1.0, sqrtf(postSNR)))

                let smoothFactor: Float = rawG > prevGain[k] ? 0.35 : 0.72
                gain[k] = smoothFactor * prevGain[k] + (1.0 - smoothFactor) * rawG
            }

            var smoothedGain = gain
            for k in 1..<(half - 1) {
                smoothedGain[k] = 0.2 * gain[k - 1] + 0.6 * gain[k] + 0.2 * gain[k + 1]
                prevGain[k] = smoothedGain[k]
            }
            prevGain[0] = smoothedGain[0]
            prevGain[half - 1] = smoothedGain[half - 1]

            eRe[0] *= smoothedGain[0]
            eIm[0] *= smoothedGain[half - 1]
            for k in 1..<half {
                let g = smoothedGain[k]
                eRe[k] *= g
                eIm[k] *= g
            }

            fft.inverse(real: eRe, imag: eIm, output: &outFrame)

            for i in 0..<fftSize {
                let w = window[i]
                output[pos + i] += outFrame[i] * w
                norm[pos + i] += w * w
            }

            pos += hop
        }

        for i in 0..<count {
            if norm[i] > 1e-4 {
                output[i] /= norm[i]
            } else {
                output[i] = residual[i]
            }
        }
        return output
    }
}
