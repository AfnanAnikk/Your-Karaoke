import Accelerate
import AVFoundation
import Foundation

public enum AudioBufferUtils {
    public static let defaultSampleRate: Double = 48_000.0

    public static func loadAudioFile(
        url: URL,
        targetSampleRate: Double = defaultSampleRate,
        forceMono: Bool = false
    ) throws -> (channels: [[Float]], sampleRate: Double) {
        let sourceFile = try AVAudioFile(forReading: url)
        let sourceFormat = sourceFile.processingFormat
        let sourceFrameCount = AVAudioFrameCount(sourceFile.length)
        guard sourceFrameCount > 0 else {
            return (forceMono ? [[]] : [[], []], targetSampleRate)
        }

        let targetChannelCount: AVAudioChannelCount = forceMono ? 1 : max(1, min(2, sourceFormat.channelCount))
        guard let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: targetSampleRate,
            channels: targetChannelCount,
            interleaved: false
        ) else {
            throw NSError(domain: "KaraokeDSP", code: -1, userInfo: [NSLocalizedDescriptionKey: "Failed to create target audio format"])
        }

        let readChunkSize: AVAudioFrameCount = 65_536
        var rawChannels = Array(repeating: [Float](), count: Int(sourceFormat.channelCount))
        for ch in 0..<rawChannels.count {
            rawChannels[ch].reserveCapacity(Int(sourceFile.length))
        }
        if let readBuffer = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: readChunkSize) {
            while sourceFile.framePosition < sourceFile.length {
                let remaining = sourceFile.length - sourceFile.framePosition
                let toRead = AVAudioFrameCount(min(Int64(readChunkSize), remaining))
                if toRead == 0 { break }
                readBuffer.frameLength = 0
                try sourceFile.read(into: readBuffer, frameCount: toRead)
                let framesRead = Int(readBuffer.frameLength)
                if framesRead == 0 { break }
                if let channelData = readBuffer.floatChannelData {
                    for ch in 0..<Int(sourceFormat.channelCount) {
                        rawChannels[ch].append(contentsOf: UnsafeBufferPointer(start: channelData[ch], count: framesRead))
                    }
                }
            }
        }

        var mixedChannels: [[Float]]
        if forceMono {
            mixedChannels = [mixToMono(rawChannels)]
        } else if rawChannels.count == 1 {
            mixedChannels = [rawChannels[0]]
        } else {
            mixedChannels = [rawChannels[0], rawChannels[1]]
        }

        if abs(sourceFormat.sampleRate - targetSampleRate) > 0.5 {
            let ratio = targetSampleRate / sourceFormat.sampleRate
            mixedChannels = mixedChannels.map { resampleLinear($0, ratio: ratio) }
        }

        _ = targetFormat
        return (mixedChannels, targetSampleRate)
    }

    public static func mixToMono(_ channels: [[Float]]) -> [Float] {
        guard !channels.isEmpty else { return [] }
        if channels.count == 1 { return channels[0] }
        let count = channels.map(\.count).min() ?? 0
        guard count > 0 else { return [] }
        var mono = [Float](repeating: 0, count: count)
        let scale = 1.0 / Float(channels.count)
        for ch in channels {
            ch.withUnsafeBufferPointer { src in
                mono.withUnsafeMutableBufferPointer { dst in
                    vDSP_vsma(src.baseAddress!, 1, [scale], dst.baseAddress!, 1, dst.baseAddress!, 1, vDSP_Length(count))
                }
            }
        }
        return mono
    }

    public static func writeAudioFile(
        url: URL,
        channels: [[Float]],
        sampleRate: Double = defaultSampleRate,
        asM4A: Bool = false
    ) throws {
        guard let first = channels.first, !first.isEmpty else {
            throw NSError(domain: "KaraokeDSP", code: -2, userInfo: [NSLocalizedDescriptionKey: "Cannot write empty audio buffer"])
        }
        let channelCount = AVAudioChannelCount(channels.count)
        let frameCount = channels.map(\.count).min() ?? first.count

        guard let pcmFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: channelCount,
            interleaved: false
        ) else {
            throw NSError(domain: "KaraokeDSP", code: -3, userInfo: [NSLocalizedDescriptionKey: "Invalid PCM format"])
        }

        let parentDir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)

        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }

        let settings: [String: Any]
        if asM4A {
            settings = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: sampleRate,
                AVNumberOfChannelsKey: Int(channelCount),
                AVEncoderBitRateKey: channelCount == 1 ? 128_000 : 192_000
            ]
        } else {
            settings = pcmFormat.settings
        }

        let fileType: AVFileType = asM4A ? .m4a : (url.pathExtension.lowercased() == "caf" ? .caf : .wav)
        let outFile = try AVAudioFile(
            forWriting: url,
            settings: settings,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
        _ = fileType

        let chunkSize = 65_536
        guard let buffer = AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: AVAudioFrameCount(chunkSize)) else {
            throw NSError(domain: "KaraokeDSP", code: -4, userInfo: [NSLocalizedDescriptionKey: "Failed to allocate PCM buffer"])
        }

        var offset = 0
        while offset < frameCount {
            let count = min(chunkSize, frameCount - offset)
            buffer.frameLength = AVAudioFrameCount(count)
            if let data = buffer.floatChannelData {
                for ch in 0..<Int(channelCount) {
                    channels[ch].withUnsafeBufferPointer { src in
                        data[ch].update(from: src.baseAddress! + offset, count: count)
                    }
                }
            }
            try outFile.write(from: buffer)
            offset += count
        }
    }

    public static func resampleLinear(_ input: [Float], ratio: Double) -> [Float] {
        guard input.count > 1, ratio > 0 else { return input }
        let outCount = max(1, Int((Double(input.count) * ratio).rounded()))
        if outCount == input.count { return input }

        let invRatio = Float(1.0 / ratio)
        var indices = [Float](repeating: 0, count: outCount)
        var start: Float = 0
        vDSP_vramp(&start, [invRatio], &indices, 1, vDSP_Length(outCount))

        let maxIndex = Float(input.count - 1)
        var lo: Float = 0
        vDSP_vclip(indices, 1, &lo, [maxIndex], &indices, 1, vDSP_Length(outCount))

        var output = [Float](repeating: 0, count: outCount)
        vDSP_vlint(input, indices, 1, &output, 1, vDSP_Length(outCount), vDSP_Length(input.count))
        return output
    }

    public static func shiftWithDrift(
        reference: [Float],
        outputCount: Int,
        baseOffsetSamples: Double,
        driftSamplesPerSample: Double
    ) -> [Float] {
        guard !reference.isEmpty, outputCount > 0 else {
            return [Float](repeating: 0, count: max(0, outputCount))
        }
        var output = [Float](repeating: 0, count: outputCount)
        let refLen = reference.count
        let step = 1.0 - driftSamplesPerSample
        reference.withUnsafeBufferPointer { refPtr in
            output.withUnsafeMutableBufferPointer { outPtr in
                let r = refPtr.baseAddress!
                let o = outPtr.baseAddress!
                for i in 0..<outputCount {
                    let srcPos = Double(i) * step - baseOffsetSamples
                    if srcPos < 0 || srcPos >= Double(refLen - 1) {
                        o[i] = 0
                    } else {
                        let idx = Int(srcPos)
                        let frac = Float(srcPos - Double(idx))
                        o[i] = r[idx] * (1.0 - frac) + r[idx + 1] * frac
                    }
                }
            }
        }
        return output
    }

    public static func rms(_ samples: ArraySlice<Float>) -> Float {
        guard !samples.isEmpty else { return 0 }
        var result: Float = 0
        samples.withUnsafeBufferPointer { ptr in
            vDSP_rmsqv(ptr.baseAddress!, 1, &result, vDSP_Length(ptr.count))
        }
        return result
    }

    public static func rms(_ samples: [Float]) -> Float {
        rms(samples[...])
    }

    public static func linearToDB(_ value: Float, floorDB: Float = -90.0) -> Float {
        guard value > 1e-9 else { return floorDB }
        return max(floorDB, 20.0 * log10f(value))
    }

    public static func dbToLinear(_ db: Float) -> Float {
        powf(10.0, db / 20.0)
    }

    public static func makeWaveform(samples: [Float], targetBins: Int = 240) -> [Float] {
        guard !samples.isEmpty, targetBins > 0 else { return [] }
        let bins = min(targetBins, samples.count)
        let binSize = Double(samples.count) / Double(bins)
        var result = [Float](repeating: 0, count: bins)
        samples.withUnsafeBufferPointer { ptr in
            let base = ptr.baseAddress!
            for i in 0..<bins {
                let start = Int(Double(i) * binSize)
                let end = min(samples.count, max(start + 1, Int(Double(i + 1) * binSize)))
                var maxVal: Float = 0
                vDSP_maxmgv(base + start, 1, &maxVal, vDSP_Length(end - start))
                result[i] = maxVal
            }
        }
        return result
    }

    public static func removeDC(_ samples: inout [Float]) {
        guard !samples.isEmpty else { return }
        var mean: Float = 0
        vDSP_meanv(samples, 1, &mean, vDSP_Length(samples.count))
        var negMean = -mean
        vDSP_vsadd(samples, 1, &negMean, &samples, 1, vDSP_Length(samples.count))
    }

    public static func softClip(_ samples: inout [Float], threshold: Float = 0.96) {
        for i in samples.indices {
            let x = samples[i]
            if x > threshold {
                samples[i] = threshold + (1.0 - threshold) * tanhf((x - threshold) / (1.0 - threshold))
            } else if x < -threshold {
                samples[i] = -threshold + (1.0 - threshold) * tanhf((x + threshold) / (1.0 - threshold))
            }
        }
    }
}

public final class RealFFT {
    public let size: Int
    public let halfSize: Int
    private let log2n: vDSP_Length
    private let setup: FFTSetup
    private var workReal: [Float]
    private var workImag: [Float]

    public init(size: Int) {
        precondition(size >= 16 && (size & (size - 1)) == 0, "FFT size must be a power of 2 >= 16")
        self.size = size
        self.halfSize = size / 2
        self.log2n = vDSP_Length(log2(Double(size)))
        guard let fftSetup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else {
            fatalError("Failed to create vDSP FFTSetup for size \(size)")
        }
        self.setup = fftSetup
        self.workReal = [Float](repeating: 0, count: halfSize)
        self.workImag = [Float](repeating: 0, count: halfSize)
    }

    deinit {
        vDSP_destroy_fftsetup(setup)
    }

    public func forward(_ input: UnsafePointer<Float>, outReal: inout [Float], outImag: inout [Float]) {
        outReal.withUnsafeMutableBufferPointer { rBuf in
            outImag.withUnsafeMutableBufferPointer { iBuf in
                var split = DSPSplitComplex(realp: rBuf.baseAddress!, imagp: iBuf.baseAddress!)
                input.withMemoryRebound(to: DSPComplex.self, capacity: halfSize) { complexPtr in
                    vDSP_ctoz(complexPtr, 2, &split, 1, vDSP_Length(halfSize))
                }
                vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(FFT_FORWARD))

                var half: Float = 0.5
                vDSP_vsmul(split.realp, 1, &half, split.realp, 1, vDSP_Length(halfSize))
                vDSP_vsmul(split.imagp, 1, &half, split.imagp, 1, vDSP_Length(halfSize))
            }
        }
    }

    public func forward(_ input: [Float], outReal: inout [Float], outImag: inout [Float]) {
        input.withUnsafeBufferPointer { ptr in
            forward(ptr.baseAddress!, outReal: &outReal, outImag: &outImag)
        }
    }

    public func inverse(real: UnsafePointer<Float>, imag: UnsafePointer<Float>, output: inout [Float]) {
        workReal.update(from: real, count: halfSize)
        workImag.update(from: imag, count: halfSize)
        workReal.withUnsafeMutableBufferPointer { rBuf in
            workImag.withUnsafeMutableBufferPointer { iBuf in
                var split = DSPSplitComplex(realp: rBuf.baseAddress!, imagp: iBuf.baseAddress!)
                vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(FFT_INVERSE))
                output.withUnsafeMutableBufferPointer { outBuf in
                    outBuf.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: halfSize) { complexPtr in
                        vDSP_ztoc(&split, 1, complexPtr, 2, vDSP_Length(halfSize))
                    }
                }
            }
        }
        var scale = 1.0 / Float(size)
        vDSP_vsmul(output, 1, &scale, &output, 1, vDSP_Length(size))
    }

    public func inverse(real: [Float], imag: [Float], output: inout [Float]) {
        real.withUnsafeBufferPointer { rPtr in
            imag.withUnsafeBufferPointer { iPtr in
                inverse(real: rPtr.baseAddress!, imag: iPtr.baseAddress!, output: &output)
            }
        }
    }
}

private extension Array where Element == Float {
    mutating func update(from ptr: UnsafePointer<Float>, count: Int) {
        self.withUnsafeMutableBufferPointer { dst in
            dst.baseAddress!.update(from: ptr, count: count)
        }
    }
}
