import Accelerate
import Foundation

public struct EchoAlignmentResult: Sendable, Codable, Equatable {

    public let delaySamples: Double

    public let delayMs: Double

    public let driftPPM: Double

    public let driftSamplesPerSample: Double

    public let confidencePSR: Double

    public let isDetected: Bool

    public let matchedWindows: Int
}

public enum EchoAligner {

    public static func align(
        mic: [Float],
        reference: [Float],
        sampleRate: Double = AudioBufferUtils.defaultSampleRate,
        maxDelaySeconds: Double? = nil
    ) -> EchoAlignmentResult {
        guard !mic.isEmpty, !reference.isEmpty else {
            return EchoAlignmentResult(
                delaySamples: 0, delayMs: 0, driftPPM: 0,
                driftSamplesPerSample: 0, confidencePSR: 0, isDetected: false, matchedWindows: 0
            )
        }

        let globalResult = estimateGlobalDelayGCCPHAT(
            mic: mic,
            reference: reference,
            sampleRate: sampleRate,
            maxDelaySeconds: maxDelaySeconds
        )

        guard globalResult.psr >= 6.5 else {
            return EchoAlignmentResult(
                delaySamples: globalResult.delaySamples,
                delayMs: globalResult.delaySamples * 1000.0 / sampleRate,
                driftPPM: 0,
                driftSamplesPerSample: 0,
                confidencePSR: globalResult.psr,
                isDetected: false,
                matchedWindows: 0
            )
        }

        let windowLen = nextPowerOfTwo(min(max(16_384, Int(sampleRate * 2.0)), 131_072))
        let hopLen = max(windowLen / 2, Int(sampleRate * 2.5))
        let searchRadius = max(256, Int(sampleRate * 0.08))

        var measurements: [(timeSample: Double, delay: Double, psr: Double)] = []
        var totalActiveWindows = 0
        let globalDelayInt = Int(globalResult.delaySamples.rounded())

        if mic.count >= windowLen {
            let fft = RealFFT(size: windowLen)
            var refStart = 0
            while true {
                let micStart = refStart + globalDelayInt
                if micStart < 0 {
                    refStart = -globalDelayInt
                    continue
                }
                if micStart + windowLen > mic.count || refStart + windowLen > reference.count {
                    break
                }

                let refRMS = AudioBufferUtils.rms(reference[refStart..<(refStart + windowLen)])
                if refRMS > 0.005 {
                    totalActiveWindows += 1
                    let peak = localGCCPHAT(
                        micSlice: mic[micStart..<(micStart + windowLen)],
                        refSlice: reference[refStart..<(refStart + windowLen)],
                        fft: fft,
                        maxAbsLag: searchRadius
                    )
                    if peak.psr >= 7.0 {
                        let absoluteDelay = Double(globalDelayInt) + peak.lag
                        let centerSample = Double(micStart + windowLen / 2)
                        measurements.append((centerSample, absoluteDelay, peak.psr))
                    }
                }
                refStart += hopLen
            }
        }

        let isDetected: Bool
        if totalActiveWindows >= 2 {
            isDetected = measurements.count >= 2 && (globalResult.psr >= 7.5 || measurements.map(\.psr).max() ?? 0 >= 9.0)
        } else {
            isDetected = globalResult.psr >= 10.5
        }

        guard isDetected else {
            return EchoAlignmentResult(
                delaySamples: globalResult.delaySamples,
                delayMs: globalResult.delaySamples * 1000.0 / sampleRate,
                driftPPM: 0,
                driftSamplesPerSample: 0,
                confidencePSR: globalResult.psr,
                isDetected: false,
                matchedWindows: measurements.count
            )
        }

        var finalDelay = globalResult.delaySamples
        var driftSamplesPerSample = 0.0

        if measurements.count >= 3 {
            var slopes: [Double] = []
            slopes.reserveCapacity(measurements.count * (measurements.count - 1) / 2)
            for i in 0..<measurements.count {
                for j in (i + 1)..<measurements.count {
                    let dt = measurements[j].timeSample - measurements[i].timeSample
                    if abs(dt) > sampleRate * 1.0 {
                        let s = (measurements[j].delay - measurements[i].delay) / dt

                        if abs(s) < 0.0015 {
                            slopes.append(s)
                        }
                    }
                }
            }
            if !slopes.isEmpty {
                slopes.sort()
                driftSamplesPerSample = slopes[slopes.count / 2]

                if abs(driftSamplesPerSample) < 1.5e-6 {
                    driftSamplesPerSample = 0.0
                }
            }

            var intercepts = measurements.map { $0.delay - driftSamplesPerSample * $0.timeSample }
            intercepts.sort()
            finalDelay = intercepts[intercepts.count / 2]
        } else if let single = measurements.first {
            finalDelay = single.delay
        }

        let avgPSR: Double
        if measurements.isEmpty {
            avgPSR = globalResult.psr
        } else {
            avgPSR = max(globalResult.psr, measurements.map(\.psr).reduce(0, +) / Double(measurements.count))
        }

        return EchoAlignmentResult(
            delaySamples: finalDelay,
            delayMs: finalDelay * 1000.0 / sampleRate,
            driftPPM: driftSamplesPerSample * 1_000_000.0,
            driftSamplesPerSample: driftSamplesPerSample,
            confidencePSR: avgPSR,
            isDetected: true,
            matchedWindows: measurements.count
        )
    }

    private static func estimateGlobalDelayGCCPHAT(
        mic: [Float],
        reference: [Float],
        sampleRate: Double,
        maxDelaySeconds: Double?
    ) -> (delaySamples: Double, psr: Double) {

        let maxFullLen = max(mic.count, reference.count)
        if let maxDelay = maxDelaySeconds, maxDelay <= 2.0, maxFullLen <= 2_000_000 {
            let chunkLen = nextPowerOfTwo(min(max(32_768, Int(sampleRate * 4.0)), min(mic.count, reference.count)))
            let maxLag = min(chunkLen / 2 - 1, Int(sampleRate * maxDelay))
            let bestStart = findMostEnergeticStart(in: reference, windowLength: chunkLen, maxEnd: min(mic.count, reference.count))
            let fft = RealFFT(size: chunkLen)
            let micEnd = min(mic.count, bestStart + chunkLen)
            let refEnd = min(reference.count, bestStart + chunkLen)
            let res = localGCCPHAT(
                micSlice: mic[bestStart..<micEnd],
                refSlice: reference[bestStart..<refEnd],
                fft: fft,
                maxAbsLag: maxLag
            )
            return (res.lag, res.psr)
        }

        let decimate = maxFullLen > 600_000 ? 4 : 2
        let coarseMic = downsampleSimple(mic, factor: decimate)
        let coarseRef = downsampleSimple(reference, factor: decimate)
        let fftLen = nextPowerOfTwo(coarseMic.count + coarseRef.count)

        let cappedFFT = min(fftLen, 262_144)
        let micLen = min(coarseMic.count, cappedFFT / 2)
        let refLen = min(coarseRef.count, cappedFFT / 2)

        let micOffset = coarseMic.count > micLen ? findMostEnergeticStart(in: coarseMic, windowLength: micLen, maxEnd: coarseMic.count) : 0
        let refOffset = coarseRef.count > refLen ? findMostEnergeticStart(in: coarseRef, windowLength: refLen, maxEnd: coarseRef.count) : 0

        let fft = RealFFT(size: cappedFFT)
        var micPad = [Float](repeating: 0, count: cappedFFT)
        var refPad = [Float](repeating: 0, count: cappedFFT)
        for i in 0..<micLen { micPad[i] = coarseMic[micOffset + i] }
        for i in 0..<refLen { refPad[i] = coarseRef[refOffset + i] }

        let maxCoarseLag: Int
        if let maxDelay = maxDelaySeconds {
            maxCoarseLag = min(cappedFFT / 2 - 1, Int(sampleRate * maxDelay / Double(decimate)))
        } else {
            maxCoarseLag = cappedFFT / 2 - 1
        }

        let coarsePeak = computeGCCPHAT(mic: micPad, ref: refPad, fft: fft, maxAbsLag: maxCoarseLag)
        let coarseDelayFull = (coarsePeak.lag + Double(micOffset - refOffset)) * Double(decimate)

        let refineLen = nextPowerOfTwo(min(max(16_384, Int(sampleRate * 2.0)), 65_536))
        let coarseInt = Int(coarseDelayFull.rounded())
        let refineRefStart = max(0, min(reference.count - refineLen, findMostEnergeticStart(in: reference, windowLength: min(refineLen, reference.count), maxEnd: reference.count)))
        let refineMicStart = refineRefStart + coarseInt

        if refineMicStart >= 0 && refineMicStart + refineLen <= mic.count && refineRefStart + refineLen <= reference.count {
            let refineFFT = RealFFT(size: refineLen)
            let fine = localGCCPHAT(
                micSlice: mic[refineMicStart..<(refineMicStart + refineLen)],
                refSlice: reference[refineRefStart..<(refineRefStart + refineLen)],
                fft: refineFFT,
                maxAbsLag: min(refineLen / 4, max(256, decimate * 32))
            )
            return (Double(coarseInt) + fine.lag, max(coarsePeak.psr, fine.psr))
        }

        return (coarseDelayFull, coarsePeak.psr)
    }

    private static func localGCCPHAT(
        micSlice: ArraySlice<Float>,
        refSlice: ArraySlice<Float>,
        fft: RealFFT,
        maxAbsLag: Int
    ) -> (lag: Double, psr: Double) {
        let n = fft.size
        var micPad = [Float](repeating: 0, count: n)
        var refPad = [Float](repeating: 0, count: n)

        let mCount = min(n, micSlice.count)
        let rCount = min(n, refSlice.count)

        micSlice.withUnsafeBufferPointer { src in
            for i in 0..<mCount { micPad[i] = src[i] }
        }
        refSlice.withUnsafeBufferPointer { src in
            for i in 0..<rCount { refPad[i] = src[i] }
        }

        var window = [Float](repeating: 1, count: n)
        vDSP_hann_window(&window, vDSP_Length(n), Int32(vDSP_HANN_NORM))
        vDSP_vmul(micPad, 1, window, 1, &micPad, 1, vDSP_Length(n))
        vDSP_vmul(refPad, 1, window, 1, &refPad, 1, vDSP_Length(n))

        return computeGCCPHAT(mic: micPad, ref: refPad, fft: fft, maxAbsLag: min(maxAbsLag, n / 2 - 1))
    }

    private static func computeGCCPHAT(
        mic: [Float],
        ref: [Float],
        fft: RealFFT,
        maxAbsLag: Int
    ) -> (lag: Double, psr: Double) {
        let n = fft.size
        let half = fft.halfSize
        var mRe = [Float](repeating: 0, count: half)
        var mIm = [Float](repeating: 0, count: half)
        var rRe = [Float](repeating: 0, count: half)
        var rIm = [Float](repeating: 0, count: half)

        fft.forward(mic, outReal: &mRe, outImag: &mIm)
        fft.forward(ref, outReal: &rRe, outImag: &rIm)

        var cRe = [Float](repeating: 0, count: half)
        var cIm = [Float](repeating: 0, count: half)

        let dcVal = mRe[0] * rRe[0]
        let dcMag = abs(dcVal) + 1e-8
        cRe[0] = dcVal / dcMag

        let nyqVal = mIm[0] * rIm[0]
        let nyqMag = abs(nyqVal) + 1e-8
        cIm[0] = nyqVal / nyqMag

        var maxCrossMag: Float = 0
        for k in 1..<half {
            let re = mRe[k] * rRe[k] + mIm[k] * rIm[k]
            let im = mIm[k] * rRe[k] - mRe[k] * rIm[k]
            let mag = sqrtf(re * re + im * im)
            if mag > maxCrossMag { maxCrossMag = mag }
            cRe[k] = re
            cIm[k] = im
        }
        let eps = max(1e-7, maxCrossMag * 1e-4)
        for k in 1..<half {
            let re = cRe[k]
            let im = cIm[k]
            let mag = sqrtf(re * re + im * im)
            let denom = powf(mag + eps, 0.90)
            cRe[k] = re / denom
            cIm[k] = im / denom
        }

        var corr = [Float](repeating: 0, count: n)
        fft.inverse(real: cRe, imag: cIm, output: &corr)

        let limit = min(maxAbsLag, n / 2 - 2)
        var bestLag = 0
        var bestVal: Float = -Float.greatestFiniteMagnitude
        var sumSq: Double = 0
        var count = 0

        for lag in (-limit)...limit {
            let idx = lag >= 0 ? lag : (n + lag)
            let v = corr[idx]
            sumSq += Double(v * v)
            count += 1
            if v > bestVal {
                bestVal = v
                bestLag = lag
            }
        }

        var sideSum: Double = 0
        var sideSumSq: Double = 0
        var sideCount = 0
        for lag in (-limit)...limit {
            if abs(lag - bestLag) <= 16 { continue }
            let idx = lag >= 0 ? lag : (n + lag)
            let v = Double(corr[idx])
            sideSum += v
            sideSumSq += v * v
            sideCount += 1
        }
        let psr: Double
        if sideCount > 10 {
            let mean = sideSum / Double(sideCount)
            let variance = max(1e-18, sideSumSq / Double(sideCount) - mean * mean)
            let std = sqrt(variance)
            psr = (Double(bestVal) - mean) / std
        } else {
            let rms = sqrt(max(1e-18, sumSq / Double(max(1, count))))
            psr = Double(bestVal) / rms
        }

        let prevIdx = (bestLag - 1 + n) % n
        let currIdx = (bestLag + n) % n
        let nextIdx = (bestLag + 1 + n) % n
        let y0 = Double(corr[prevIdx])
        let y1 = Double(corr[currIdx])
        let y2 = Double(corr[nextIdx])
        let denom = y0 - 2.0 * y1 + y2
        var frac = 0.0
        if abs(denom) > 1e-12 {
            frac = max(-0.5, min(0.5, 0.5 * (y0 - y2) / denom))
        }

        return (Double(bestLag) + frac, psr)
    }

    private static func findMostEnergeticStart(in signal: [Float], windowLength: Int, maxEnd: Int) -> Int {
        guard maxEnd > windowLength else { return 0 }
        let maxStart = maxEnd - windowLength
        let stride = max(4096, windowLength / 4)
        var bestStart = 0
        var bestEnergy: Float = -1
        var pos = 0
        while pos <= maxStart {
            var e: Float = 0
            signal.withUnsafeBufferPointer { ptr in
                vDSP_svesq(ptr.baseAddress! + pos, 1, &e, vDSP_Length(windowLength))
            }
            if e > bestEnergy {
                bestEnergy = e
                bestStart = pos
            }
            pos += stride
        }
        return bestStart
    }

    private static func downsampleSimple(_ input: [Float], factor: Int) -> [Float] {
        guard factor > 1, input.count > factor else { return input }
        let outCount = input.count / factor
        var out = [Float](repeating: 0, count: outCount)
        let inv = 1.0 / Float(factor)
        input.withUnsafeBufferPointer { src in
            for i in 0..<outCount {
                var sum: Float = 0
                let base = i * factor
                for j in 0..<factor {
                    sum += src[base + j]
                }
                out[i] = sum * inv
            }
        }
        return out
    }

    public static func nextPowerOfTwo(_ n: Int) -> Int {
        guard n > 1 else { return 2 }
        var p = 1
        while p < n { p <<= 1 }
        return p
    }
}
