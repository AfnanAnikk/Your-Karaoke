import Accelerate
import AVFoundation
import AppKit
import Combine
import CoreAudio
import Foundation
import KaraokeDSP

private final class SampleReferenceQueue: @unchecked Sendable {
    private let lock = NSLock()
    private var samples: [Float] = []
    private var readIndex: Int = 0

    func reset() {
        lock.lock()
        samples.removeAll(keepingCapacity: true)
        readIndex = 0
        lock.unlock()
    }

    func append(_ buffer: UnsafePointer<Float>, count: Int) {
        guard count > 0 else { return }
        lock.lock()
        samples.append(contentsOf: UnsafeBufferPointer(start: buffer, count: count))
        lock.unlock()
    }

    func pop(count: Int) -> [Float] {
        var out = [Float](repeating: 0, count: count)
        lock.lock()
        let available = samples.count - readIndex
        let toCopy = min(count, max(0, available))
        if toCopy > 0 {
            for i in 0..<toCopy {
                out[i] = samples[readIndex + i]
            }
            readIndex += toCopy
            if readIndex > 65_536 && readIndex > samples.count / 2 {
                samples.removeFirst(readIndex)
                readIndex = 0
            }
        }
        lock.unlock()
        return out
    }
}

private final class RecordingFileWriters: @unchecked Sendable {
    private let lock = NSLock()
    private var rawMicFile: AVAudioFile?
    private var refFile: AVAudioFile?

    func setFiles(rawMic: AVAudioFile?, ref: AVAudioFile?) {
        lock.lock()
        rawMicFile = rawMic
        refFile = ref
        lock.unlock()
    }

    func closeAll() {
        lock.lock()
        rawMicFile = nil
        refFile = nil
        lock.unlock()
    }

    func writeMic(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        try? rawMicFile?.write(from: buffer)
        lock.unlock()
    }

    func writeRef(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        try? refFile?.write(from: buffer)
        lock.unlock()
    }

    func truncate(
        rawURL: URL,
        refURL: URL?,
        keepFrames: Int64,
        monoFormat: AVAudioFormat
    ) {
        lock.lock()
        rawMicFile = nil
        refFile = nil
        rawMicFile = Self.rewriteKeepingFrames(url: rawURL, keepFrames: keepFrames, format: monoFormat)
        if let rURL = refURL {
            refFile = Self.rewriteKeepingFrames(url: rURL, keepFrames: keepFrames, format: monoFormat)
        }
        lock.unlock()
    }

    private static func rewriteKeepingFrames(
        url: URL,
        keepFrames: Int64,
        format: AVAudioFormat
    ) -> AVAudioFile? {
        var kept: [Float] = []
        if keepFrames > 0, FileManager.default.fileExists(atPath: url.path) {
            if let src = try? AVAudioFile(forReading: url) {
                let toKeep = min(keepFrames, src.length)
                kept.reserveCapacity(Int(toKeep))
                let chunkSize: AVAudioFrameCount = 65_536
                if let buf = AVAudioPCMBuffer(pcmFormat: src.processingFormat, frameCapacity: chunkSize) {
                    var copied: Int64 = 0
                    while copied < toKeep && src.framePosition < src.length {
                        let req = AVAudioFrameCount(min(Int64(chunkSize), min(toKeep - copied, src.length - src.framePosition)))
                        if req == 0 { break }
                        buf.frameLength = 0
                        if (try? src.read(into: buf, frameCount: req)) == nil { break }
                        let got = Int(buf.frameLength)
                        if got == 0 { break }
                        if let chData = buf.floatChannelData {
                            kept.append(contentsOf: UnsafeBufferPointer(start: chData[0], count: got))
                        }
                        copied += Int64(got)
                    }
                }
            }
        }

        try? FileManager.default.removeItem(at: url)
        guard let outFile = try? AVAudioFile(
            forWriting: url,
            settings: format.settings,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        ) else {
            return nil
        }

        if !kept.isEmpty {
            let chunkSize = 65_536
            if let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(chunkSize)) {
                var offset = 0
                while offset < kept.count {
                    let count = min(chunkSize, kept.count - offset)
                    buf.frameLength = AVAudioFrameCount(count)
                    kept.withUnsafeBufferPointer { src in
                        buf.floatChannelData![0].update(from: src.baseAddress! + offset, count: count)
                    }
                    try? outFile.write(from: buf)
                    offset += count
                }
            }
        }
        return outFile
    }
}

private final class RecordingTapState: @unchecked Sendable {
    private let lock = NSLock()
    private var _isRecording = false
    private var _isPaused = false
    private var _capturedFrames: Int64 = 0
    private var _lastFrameHostTime: CFAbsoluteTime = 0
    private var _sampleRate: Double = AudioBufferUtils.defaultSampleRate
    private var _framesPerBar: Int = 1470
    private var _framesInCurrentBar: Int = 0
    private var _barPeak: Float = 0
    private var _levels: [Float] = []

    func configure(sampleRate: Double, barsPerSecond: Double = 30.0) {
        lock.lock()
        _sampleRate = max(1.0, sampleRate)
        _framesPerBar = max(1, Int((sampleRate / barsPerSecond).rounded()))
        _framesInCurrentBar = 0
        _barPeak = 0
        _capturedFrames = 0
        _lastFrameHostTime = CFAbsoluteTimeGetCurrent()
        _levels.removeAll(keepingCapacity: true)
        _levels.reserveCapacity(9000)
        lock.unlock()
    }

    func setRecording(_ active: Bool, paused: Bool) {
        lock.lock()
        _isRecording = active
        _isPaused = paused
        _lastFrameHostTime = CFAbsoluteTimeGetCurrent()
        lock.unlock()
    }

    func snapshot() -> (isRecording: Bool, isPaused: Bool) {
        lock.lock()
        let res = (_isRecording, _isPaused)
        lock.unlock()
        return res
    }

    func pushSamples(_ samples: UnsafePointer<Float>, frameCount: Int) {
        lock.lock()
        guard _isRecording && !_isPaused else {
            lock.unlock()
            return
        }
        var offset = 0
        while offset < frameCount {
            let remaining = frameCount - offset
            let needed = _framesPerBar - _framesInCurrentBar
            let chunk = min(remaining, needed)
            var slicePeak: Float = 0
            vDSP_maxmgv(samples + offset, 1, &slicePeak, vDSP_Length(chunk))
            if slicePeak > _barPeak { _barPeak = slicePeak }
            _framesInCurrentBar += chunk
            _capturedFrames += Int64(chunk)
            offset += chunk
            if _framesInCurrentBar >= _framesPerBar {
                let db = AudioBufferUtils.linearToDB(_barPeak, floorDB: -54.0)
                let norm = max(0.0, min(1.0, (db + 54.0) / 51.0))
                let shaped = norm < 0.08 ? 0.0 : powf(norm, 1.35)
                _levels.append(shaped)
                _barPeak = 0
                _framesInCurrentBar = 0
            }
        }
        _lastFrameHostTime = CFAbsoluteTimeGetCurrent()
        lock.unlock()
    }

    func rewind(toFrame targetFrame: Int64) {
        lock.lock()
        let clamped = max(0, min(_capturedFrames, targetFrame))
        _capturedFrames = clamped
        let keepBars = Int(clamped / Int64(_framesPerBar))
        if keepBars < _levels.count {
            _levels.removeSubrange(keepBars..<_levels.count)
        }
        _framesInCurrentBar = Int(clamped % Int64(_framesPerBar))
        _barPeak = 0
        _lastFrameHostTime = CFAbsoluteTimeGetCurrent()
        lock.unlock()
    }

    func currentFrames() -> Int64 {
        lock.lock()
        let tf = _capturedFrames
        lock.unlock()
        return tf
    }

    func interpolatedElapsed() -> Double {
        lock.lock()
        let base = Double(_capturedFrames) / _sampleRate
        if _isRecording && !_isPaused {
            let dt = min(0.06, max(0.0, CFAbsoluteTimeGetCurrent() - _lastFrameHostTime))
            lock.unlock()
            return base + dt
        }
        lock.unlock()
        return base
    }

    func levelsSnapshot() -> [Float] {
        lock.lock()
        let copy = _levels
        lock.unlock()
        return copy
    }

    func levelsCount() -> Int {
        lock.lock()
        let c = _levels.count
        lock.unlock()
        return c
    }

    func readLevelsSlice(range: ClosedRange<Int>) -> [Float] {
        lock.lock()
        guard !_levels.isEmpty else {
            lock.unlock()
            return []
        }
        let lo = max(0, min(_levels.count - 1, range.lowerBound))
        let hi = max(lo, min(_levels.count - 1, range.upperBound))
        let slice = Array(_levels[lo...hi])
        lock.unlock()
        return slice
    }

    func readMinimapLevels(targetCount: Int) -> [Float] {
        lock.lock()
        let total = _levels.count
        guard total > 0, targetCount > 0 else {
            lock.unlock()
            return []
        }
        if total <= targetCount {
            let copy = _levels
            lock.unlock()
            return copy
        }
        var out = [Float](repeating: 0, count: targetCount)
        let step = Double(total) / Double(targetCount)
        for i in 0..<targetCount {
            let s = Int(Double(i) * step)
            let e = min(total, max(s + 1, Int(Double(i + 1) * step)))
            var peak: Float = 0
            for j in s..<e {
                let v = _levels[j]
                if v > peak { peak = v }
            }
            out[i] = peak
        }
        lock.unlock()
        return out
    }
}

struct AudioInputDevice: Identifiable, Equatable {
    let id: AudioDeviceID
    let name: String
}

@MainActor
final class AudioStudioController: ObservableObject {
    @Published var recordings: [RecordingItem] = []
    @Published var backingTracks: [BackingTrackInfo] = []
    @Published var selectedRecordingID: UUID?
    @Published var activeBackingTrackID: UUID?

    @Published var settings: AudioProcessingSettings = AudioProcessingSettings()
    @Published var listeningMode: ListeningMode = .karaokeMix

    @Published var isRecording = false
    @Published var isRecordingPaused = false
    @Published var pausedScrubTime: Double? = nil
    @Published var activeRecordingTitle: String = "New Take"
    @Published var liveBackingActive = false
    let liveBarsPerSecond: Double = 30.0

    @Published var isPreviewingBacking = false

    @Published var isPlaying = false
    @Published var playbackDuration: Double = 0
    @Published var playbackSeekTick: Int = 0
    @Published var selectedWaveformPeak: Float = 1.0

    private var _playbackOffsetSeconds: Double = 0
    private var _playbackHostTime: CFAbsoluteTime = 0
    private var pbEndTimer: Timer?

    @Published var isProcessing = false
    @Published var processingProgress: Double = 0
    @Published var processingMessage: String = ""
    @Published var errorMessage: String?
    @Published var availableInputs: [AudioInputDevice] = []
    @Published var selectedInputID: AudioDeviceID?
    @Published var hasMicPermission = true

    let store = RecordingStore()

    private var recordEngine: AVAudioEngine?
    private var playbackEngine: AVAudioEngine?
    private var previewPlayer: AVAudioPlayer?

    private var pbVocalPlayer: AVAudioPlayerNode?
    private var pbBackingPlayer: AVAudioPlayerNode?
    private var pbEQ: AVAudioUnitEQ?
    private var pbCompressor: AVAudioUnitEffect?
    private var pbReverb: AVAudioUnitReverb?
    private var pbVocalMixer: AVAudioMixerNode?
    private var pbBackingMixer: AVAudioMixerNode?
    private var pbScheduleGeneration: Int = 0

    private var cachedRecID: UUID?
    private var cachedMode: ListeningMode?
    private var cachedVocalMono: [Float]?
    private var cachedBackingChannels: [[Float]]?
    private var cachedSampleRate: Double = AudioBufferUtils.defaultSampleRate

    private var monEQ: AVAudioUnitEQ?
    private var monCompressor: AVAudioUnitEffect?
    private var monReverb: AVAudioUnitReverb?
    private var monGainMixer: AVAudioMixerNode?

    private var currentTakeID: UUID?
    private var currentRawMicURL: URL?
    private var currentAlignedRefURL: URL?
    private var currentMonoFormat: AVAudioFormat?
    private var currentStereoFormat: AVAudioFormat?
    private var recBackingPlayer: AVAudioPlayerNode?
    private var recBackingChannels: [[Float]]?
    private var currentTakeSampleRate: Double = AudioBufferUtils.defaultSampleRate
    private let fileWriters = RecordingFileWriters()
    private let refQueue = SampleReferenceQueue()
    private let tapState = RecordingTapState()

    func liveRecordingElapsed() -> Double {
        tapState.interpolatedElapsed()
    }

    func liveLevelsSlice(range: ClosedRange<Int>) -> [Float] {
        tapState.readLevelsSlice(range: range)
    }

    func liveLevelsCount() -> Int {
        tapState.levelsCount()
    }

    func liveMinimapLevels(targetCount: Int) -> [Float] {
        tapState.readMinimapLevels(targetCount: targetCount)
    }

    func currentPlaybackTime() -> Double {
        if isPlaying {
            let t = _playbackOffsetSeconds + max(0, CFAbsoluteTimeGetCurrent() - _playbackHostTime)
            return min(playbackDuration, t)
        }
        return min(playbackDuration, max(0, _playbackOffsetSeconds))
    }

    private var persistWorkItem: DispatchWorkItem?
    private let persistQueue = DispatchQueue(label: "com.local.yourkaraoke.persist", qos: .utility)

    var selectedRecording: RecordingItem? {
        recordings.first { $0.id == selectedRecordingID }
    }

    var activeBackingTrack: BackingTrackInfo? {
        backingTracks.first { $0.id == activeBackingTrackID }
    }

    init() {
        let state = store.loadState()
        self.recordings = state.recordings.sorted { $0.createdAt > $1.createdAt }
        self.backingTracks = state.backingTracks.sorted { $0.importedAt > $1.importedAt }
        self.selectedRecordingID = recordings.first?.id
        self.activeBackingTrackID = backingTracks.first?.id
        if let first = recordings.first {
            self.settings = first.settings
            self.playbackDuration = first.durationSeconds
            self.selectedWaveformPeak = max(0.08, first.waveform.max() ?? 1.0)
            self.listeningMode = first.backingTrackID != nil ? .karaokeMix : .cleanVocal
        }
        refreshInputDevices()
        checkMicPermission()
    }

    func checkMicPermission() {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            hasMicPermission = true
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                Task { @MainActor [weak self] in
                    self?.hasMicPermission = granted
                }
            }
        default:
            hasMicPermission = false
        }
    }

    func refreshInputDevices() {
        var propertyAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &propertyAddress, 0, nil, &dataSize) == noErr else { return }
        let count = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        var deviceIDs = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &propertyAddress, 0, nil, &dataSize, &deviceIDs) == noErr else { return }

        var inputs: [AudioInputDevice] = []
        for id in deviceIDs {
            var inputAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyStreamConfiguration,
                mScope: kAudioDevicePropertyScopeInput,
                mElement: kAudioObjectPropertyElementMain
            )
            var size: UInt32 = 0
            if AudioObjectGetPropertyDataSize(id, &inputAddr, 0, nil, &size) == noErr && size > 0 {
                let rawPtr = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
                defer { rawPtr.deallocate() }
                if AudioObjectGetPropertyData(id, &inputAddr, 0, nil, &size, rawPtr) == noErr {
                    let abl = rawPtr.assumingMemoryBound(to: AudioBufferList.self)
                    if abl.pointee.mNumberBuffers > 0 {
                        var nameAddr = AudioObjectPropertyAddress(
                            mSelector: kAudioDevicePropertyDeviceNameCFString,
                            mScope: kAudioObjectPropertyScopeGlobal,
                            mElement: kAudioObjectPropertyElementMain
                        )
                        var cfName: Unmanaged<CFString>?
                        var nameSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
                        if AudioObjectGetPropertyData(id, &nameAddr, 0, nil, &nameSize, &cfName) == noErr,
                           let str = cfName?.takeRetainedValue() as String? {
                            inputs.append(AudioInputDevice(id: id, name: str))
                        }
                    }
                }
            }
        }
        availableInputs = inputs
        if selectedInputID == nil {
            selectedInputID = inputs.first?.id
        }
    }

    func selectRecording(_ item: RecordingItem) {
        stopPlayback()
        invalidatePlaybackCache()
        selectedRecordingID = item.id
        settings = item.settings
        _playbackOffsetSeconds = 0
        playbackDuration = item.durationSeconds
        selectedWaveformPeak = max(0.08, item.waveform.max() ?? 1.0)
        playbackSeekTick &+= 1
        listeningMode = item.backingTrackID != nil ? .karaokeMix : .cleanVocal
        if let btID = item.backingTrackID, backingTracks.contains(where: { $0.id == btID }) {
            activeBackingTrackID = btID
        }
    }

    func applySettingsChange() {
        if let idx = recordings.firstIndex(where: { $0.id == selectedRecordingID }) {
            recordings[idx].settings = settings
            schedulePersistLibrary()
        }

        if let eq = pbEQ {
            VocalChainProcessor.configureEQ(eq, enabled: listeningMode != .originalMic && settings.vocalFX.vocalPolishEnabled)
        }
        if let comp = pbCompressor {
            VocalChainProcessor.configureCompressor(comp, enabled: listeningMode != .originalMic && settings.vocalFX.vocalPolishEnabled)
        }
        if let reverb = pbReverb {
            VocalChainProcessor.configureReverb(
                reverb,
                preset: listeningMode != .originalMic ? settings.vocalFX.reverbPreset : .off,
                wetMix: listeningMode != .originalMic ? settings.vocalFX.reverbMix : 0
            )
        }
        if let vMix = pbVocalMixer {
            vMix.outputVolume = settings.vocalFX.vocalGain
        }
        if let bMix = pbBackingMixer {
            bMix.outputVolume = listeningMode == .karaokeMix ? settings.vocalFX.backingGain : 0.0
        }

        if let eq = monEQ {
            VocalChainProcessor.configureEQ(eq, enabled: settings.liveMonitorEnabled && settings.vocalFX.vocalPolishEnabled)
        }
        if let comp = monCompressor {
            VocalChainProcessor.configureCompressor(comp, enabled: settings.liveMonitorEnabled && settings.vocalFX.vocalPolishEnabled)
        }
        if let reverb = monReverb {
            VocalChainProcessor.configureReverb(
                reverb,
                preset: settings.liveMonitorEnabled ? settings.vocalFX.reverbPreset : .off,
                wetMix: settings.liveMonitorEnabled ? settings.vocalFX.reverbMix : 0
            )
        }
        if let monGain = monGainMixer {
            monGain.outputVolume = settings.liveMonitorEnabled ? min(1.0, settings.vocalFX.vocalGain) : 0.0
        }
    }

    func setListeningMode(_ mode: ListeningMode) {
        listeningMode = mode
        invalidatePlaybackCache()
        if isPlaying {
            let t = currentPlaybackTime()
            playSelectedRecording(from: t)
        }
    }

    func importBackingTrack(url: URL) {
        do {
            let track = try store.importBackingTrack(from: url)
            backingTracks.insert(track, at: 0)
            activeBackingTrackID = track.id
            persistLibraryNow()
        } catch {
            errorMessage = "Could not import audio file: \(error.localizedDescription)"
        }
    }

    func deleteBackingTrack(_ track: BackingTrackInfo) {
        stopPreviewBacking()
        store.deleteBackingTrack(track)
        backingTracks.removeAll { $0.id == track.id }
        if activeBackingTrackID == track.id {
            activeBackingTrackID = backingTracks.first?.id
        }
        persistLibraryNow()
    }

    func togglePreviewBacking(_ track: BackingTrackInfo) {
        if isPreviewingBacking {
            stopPreviewBacking()
            return
        }
        stopPlayback()
        do {
            let url = store.backingTrackURL(for: track)
            let player = try AVAudioPlayer(contentsOf: url)
            player.volume = 0.65
            player.prepareToPlay()
            player.play()
            previewPlayer = player
            isPreviewingBacking = true
        } catch {
            errorMessage = "Could not preview track: \(error.localizedDescription)"
        }
    }

    func stopPreviewBacking() {
        previewPlayer?.stop()
        previewPlayer = nil
        isPreviewingBacking = false
    }

    func toggleRecording() {
        if isRecording {
            stopRecording()
        } else {
            startRecording()
        }
    }

    private func defaultInputDeviceID() -> AudioDeviceID? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var devID: AudioDeviceID = 0
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &devID) == noErr else {
            return nil
        }
        return devID
    }

    func startRecording() {
        stopPlayback()
        stopPreviewBacking()

        guard hasMicPermission else {
            checkMicPermission()
            errorMessage = "Please allow Microphone access in System Settings → Privacy & Security → Microphone."
            return
        }

        let takeID = UUID()
        let folder = store.recordingFolder(for: takeID)
        let rawMicURL = folder.appendingPathComponent("mic_raw.caf")
        let alignedRefURL = folder.appendingPathComponent("ref_aligned.caf")

        let engine = AVAudioEngine()
        let inputNode = engine.inputNode

        if let devID = selectedInputID,
           let sysDefault = defaultInputDeviceID(),
           devID != sysDefault,
           let au = inputNode.audioUnit {
            var mutableID = devID
            AudioUnitSetProperty(au, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &mutableID, UInt32(MemoryLayout<AudioDeviceID>.size))
        }

        let hwFormat = inputNode.outputFormat(forBus: 0)
        let sampleRate = hwFormat.sampleRate > 0 ? hwFormat.sampleRate : AudioBufferUtils.defaultSampleRate
        currentTakeSampleRate = sampleRate

        guard hwFormat.channelCount > 0,
              let monoFormat = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: sampleRate,
                channels: 1,
                interleaved: false
              ),
              let stereoFormat = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: sampleRate,
                channels: 2,
                interleaved: false
              ) else {
            try? FileManager.default.removeItem(at: folder)
            errorMessage = "No active microphone input format found."
            return
        }

        let rawMicFile: AVAudioFile
        do {
            rawMicFile = try AVAudioFile(forWriting: rawMicURL, settings: monoFormat.settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        } catch {
            try? FileManager.default.removeItem(at: folder)
            errorMessage = "Failed to create recording file: \(error.localizedDescription)"
            return
        }

        let inputAdapter = AVAudioMixerNode()
        let eq = AVAudioUnitEQ(numberOfBands: 4)
        let comp = AVAudioUnitEffect(audioComponentDescription: VocalChainProcessor.createGentleCompressorDescription())
        let reverb = AVAudioUnitReverb()
        let monMixer = AVAudioMixerNode()

        engine.attach(inputAdapter)
        engine.attach(eq)
        engine.attach(comp)
        engine.attach(reverb)
        engine.attach(monMixer)

        engine.connect(inputNode, to: inputAdapter, format: nil)
        engine.connect(inputAdapter, to: eq, format: stereoFormat)
        engine.connect(eq, to: comp, format: stereoFormat)
        engine.connect(comp, to: reverb, format: stereoFormat)
        engine.connect(reverb, to: monMixer, format: stereoFormat)
        engine.connect(monMixer, to: engine.mainMixerNode, format: stereoFormat)

        let monOn = settings.liveMonitorEnabled
        VocalChainProcessor.configureEQ(eq, enabled: monOn && settings.vocalFX.vocalPolishEnabled)
        VocalChainProcessor.configureCompressor(comp, enabled: monOn && settings.vocalFX.vocalPolishEnabled)
        VocalChainProcessor.configureReverb(reverb, preset: monOn ? settings.vocalFX.reverbPreset : .off, wetMix: monOn ? settings.vocalFX.reverbMix : 0)
        monMixer.outputVolume = monOn ? min(1.0, settings.vocalFX.vocalGain) : 0.0

        self.monEQ = eq
        self.monCompressor = comp
        self.monReverb = reverb
        self.monGainMixer = monMixer

        refQueue.reset()
        let useBacking = settings.playBackingTrackWhileRecording && activeBackingTrack != nil
        var backingPlayer: AVAudioPlayerNode?
        var refFile: AVAudioFile?
        var loadedBackingChannels: [[Float]]? = nil

        if useBacking, let track = activeBackingTrack {
            let trackURL = store.backingTrackURL(for: track)
            do {
                let loaded = try AudioBufferUtils.loadAudioFile(url: trackURL, targetSampleRate: sampleRate, forceMono: false)
                let frameCount = loaded.channels.map(\.count).min() ?? 0
                if frameCount > 0,
                   let backingBuf = AVAudioPCMBuffer(pcmFormat: stereoFormat, frameCapacity: AVAudioFrameCount(frameCount)) {
                    backingBuf.frameLength = AVAudioFrameCount(frameCount)
                    loaded.channels[0].withUnsafeBufferPointer { srcL in
                        backingBuf.floatChannelData![0].update(from: srcL.baseAddress!, count: frameCount)
                    }
                    let rightCh = loaded.channels.count > 1 ? loaded.channels[1] : loaded.channels[0]
                    rightCh.withUnsafeBufferPointer { srcR in
                        backingBuf.floatChannelData![1].update(from: srcR.baseAddress!, count: frameCount)
                    }
                    loadedBackingChannels = [loaded.channels[0], rightCh]

                    let bp = AVAudioPlayerNode()
                    let bgMixer = AVAudioMixerNode()
                    engine.attach(bp)
                    engine.attach(bgMixer)
                    engine.connect(bp, to: bgMixer, format: stereoFormat)
                    engine.connect(bgMixer, to: engine.mainMixerNode, format: stereoFormat)
                    bgMixer.outputVolume = settings.vocalFX.backingGain

                    refFile = try AVAudioFile(forWriting: alignedRefURL, settings: monoFormat.settings, commonFormat: .pcmFormatFloat32, interleaved: false)

                    let queue = self.refQueue
                    let state = self.tapState
                    bp.installTap(onBus: 0, bufferSize: 1024, format: nil) { buffer, _ in
                        let snap = state.snapshot()
                        guard snap.isRecording && !snap.isPaused else { return }
                        let n = Int(buffer.frameLength)
                        guard n > 0, let data = buffer.floatChannelData else { return }
                        var mono = [Float](repeating: 0, count: n)
                        let chCount = Int(buffer.format.channelCount)
                        if chCount >= 2 {
                            for i in 0..<n { mono[i] = 0.5 * (data[0][i] + data[1][i]) }
                        } else {
                            for i in 0..<n { mono[i] = data[0][i] }
                        }
                        queue.append(&mono, count: n)
                    }

                    bp.scheduleBuffer(backingBuf, at: nil)
                    backingPlayer = bp
                }
            } catch {
                errorMessage = "Backing track playback failed: \(error.localizedDescription)"
            }
        }

        let nextCount = recordings.count + 1
        self.activeRecordingTitle = useBacking && activeBackingTrack != nil
            ? "\(activeBackingTrack!.title) — Take \(nextCount)"
            : "Karaoke Take \(nextCount)"

        self.currentRawMicURL = rawMicURL
        self.currentAlignedRefURL = refFile != nil ? alignedRefURL : nil
        self.currentMonoFormat = monoFormat
        self.currentStereoFormat = stereoFormat
        self.recBackingPlayer = backingPlayer
        self.recBackingChannels = loadedBackingChannels
        self.currentTakeID = takeID
        self.pausedScrubTime = nil
        self.liveBackingActive = backingPlayer != nil

        let writers = self.fileWriters
        writers.setFiles(rawMic: rawMicFile, ref: refFile)
        let hasRefFile = refFile != nil
        let queue = self.refQueue
        let state = self.tapState
        state.configure(sampleRate: sampleRate, barsPerSecond: liveBarsPerSecond)

        inputNode.installTap(onBus: 0, bufferSize: 1024, format: nil) { buffer, _ in
            let snap = state.snapshot()
            guard snap.isRecording && !snap.isPaused else { return }
            let n = Int(buffer.frameLength)
            guard n > 0, let data = buffer.floatChannelData else { return }

            let chCount = Int(buffer.format.channelCount)
            var monoPtr = UnsafePointer<Float>(data[0])
            var mixedMono: [Float]? = nil

            if let mBuf = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: AVAudioFrameCount(n)) {
                mBuf.frameLength = AVAudioFrameCount(n)
                let dst = mBuf.floatChannelData![0]
                if chCount == 1 {
                    dst.update(from: data[0], count: n)
                } else {
                    memset(dst, 0, n * MemoryLayout<Float>.size)
                    var scale = 1.0 / Float(chCount)
                    for ch in 0..<chCount {
                        vDSP_vsma(data[ch], 1, &scale, dst, 1, dst, 1, vDSP_Length(n))
                    }
                }
                writers.writeMic(mBuf)
                monoPtr = UnsafePointer(dst)
            } else if chCount > 1 {
                var tmp = [Float](repeating: 0, count: n)
                var scale = 1.0 / Float(chCount)
                tmp.withUnsafeMutableBufferPointer { dstBuf in
                    let p = dstBuf.baseAddress!
                    for ch in 0..<chCount {
                        vDSP_vsma(data[ch], 1, &scale, p, 1, p, 1, vDSP_Length(n))
                    }
                }
                mixedMono = tmp
            }

            if hasRefFile {
                let refChunk = queue.pop(count: n)
                if let rBuf = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: AVAudioFrameCount(n)) {
                    rBuf.frameLength = AVAudioFrameCount(n)
                    refChunk.withUnsafeBufferPointer { src in
                        rBuf.floatChannelData![0].update(from: src.baseAddress!, count: n)
                    }
                    writers.writeRef(rBuf)
                }
            }

            if let tmp = mixedMono {
                tmp.withUnsafeBufferPointer { state.pushSamples($0.baseAddress!, frameCount: n) }
            } else {
                state.pushSamples(monoPtr, frameCount: n)
            }
        }

        do {
            tapState.setRecording(true, paused: false)
            try engine.start()
            backingPlayer?.play()
            recordEngine = engine
            isRecording = true
            isRecordingPaused = false
        } catch {
            tapState.setRecording(false, paused: false)
            errorMessage = "Could not start audio engine: \(error.localizedDescription)"
            cleanupRecordEngine()
            try? FileManager.default.removeItem(at: folder)
        }
    }

    private func rescheduleRecordingBacking(fromFrame startFrame: Int) {
        guard let bp = recBackingPlayer,
              let stereoFormat = currentStereoFormat,
              let channels = recBackingChannels,
              channels.count >= 2 else { return }

        bp.stop()
        refQueue.reset()

        let total = min(channels[0].count, channels[1].count)
        let clampedStart = max(0, min(total, startFrame))
        let remaining = total - clampedStart
        guard remaining > 0,
              let buf = AVAudioPCMBuffer(pcmFormat: stereoFormat, frameCapacity: AVAudioFrameCount(remaining)) else {
            return
        }
        buf.frameLength = AVAudioFrameCount(remaining)
        channels[0].withUnsafeBufferPointer { srcL in
            buf.floatChannelData![0].update(from: srcL.baseAddress! + clampedStart, count: remaining)
        }
        channels[1].withUnsafeBufferPointer { srcR in
            buf.floatChannelData![1].update(from: srcR.baseAddress! + clampedStart, count: remaining)
        }
        bp.scheduleBuffer(buf, at: nil)
    }

    func togglePauseRecording() {
        guard isRecording else { return }
        if isRecordingPaused {
            let currentFrames = tapState.currentFrames()
            let targetFrames: Int64
            if let scrub = pausedScrubTime {
                targetFrames = max(0, min(currentFrames, Int64((scrub * currentTakeSampleRate).rounded())))
            } else {
                targetFrames = currentFrames
            }

            let didRewind = targetFrames < (currentFrames - Int64(currentTakeSampleRate * 0.04))
            if didRewind, let rawURL = currentRawMicURL, let monoFmt = currentMonoFormat {
                fileWriters.truncate(
                    rawURL: rawURL,
                    refURL: currentAlignedRefURL,
                    keepFrames: targetFrames,
                    monoFormat: monoFmt
                )
                tapState.rewind(toFrame: targetFrames)
                rescheduleRecordingBacking(fromFrame: Int(targetFrames))
            }

            pausedScrubTime = nil
            isRecordingPaused = false
            tapState.setRecording(true, paused: false)
            recBackingPlayer?.play()
        } else {
            tapState.setRecording(true, paused: true)
            recBackingPlayer?.pause()
            pausedScrubTime = Double(tapState.currentFrames()) / currentTakeSampleRate
            isRecordingPaused = true
        }
    }

    func scrubPausedRecording(to seconds: Double) {
        guard isRecording && isRecordingPaused else { return }
        let dur = Double(tapState.currentFrames()) / currentTakeSampleRate
        pausedScrubTime = max(0, min(dur, seconds))
    }

    func scrubPausedRecording(by delta: Double) {
        guard isRecording && isRecordingPaused else { return }
        let dur = Double(tapState.currentFrames()) / currentTakeSampleRate
        let base = pausedScrubTime ?? dur
        pausedScrubTime = max(0, min(dur, base + delta))
    }

    func stopRecording() {
        guard isRecording, let takeID = currentTakeID else { return }
        let finalDuration = max(0.1, Double(tapState.currentFrames()) / currentTakeSampleRate)
        let capturedLevels = tapState.levelsSnapshot()
        let hadRef = currentAlignedRefURL != nil
        let usedBacking = (settings.playBackingTrackWhileRecording ? activeBackingTrack : nil)
        let takeSettings = settings
        let title = activeRecordingTitle

        isRecording = false
        isRecordingPaused = false
        pausedScrubTime = nil
        tapState.setRecording(false, paused: false)
        liveBackingActive = false

        cleanupRecordEngine()

        let item = RecordingItem(
            id: takeID,
            title: title,
            createdAt: Date(),
            durationSeconds: finalDuration,
            rawMicFilename: "mic_raw.caf",
            alignedRefFilename: hadRef ? "ref_aligned.caf" : nil,
            cleanVocalFilename: nil,
            backingTrackID: usedBacking?.id,
            backingTrackTitle: usedBacking?.title,
            waveform: capturedLevels,
            echoStats: nil,
            settings: takeSettings
        )

        recordings.insert(item, at: 0)
        selectedRecordingID = item.id
        selectedWaveformPeak = max(0.08, capturedLevels.max() ?? 1.0)
        _playbackOffsetSeconds = 0
        playbackDuration = finalDuration
        playbackSeekTick &+= 1
        listeningMode = usedBacking != nil ? .karaokeMix : .cleanVocal
        invalidatePlaybackCache()
        persistLibraryNow()

        processRecording(item)
    }

    private func cleanupRecordEngine() {
        if let engine = recordEngine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
        recordEngine = nil
        fileWriters.closeAll()
        currentRawMicURL = nil
        currentAlignedRefURL = nil
        currentMonoFormat = nil
        currentStereoFormat = nil
        recBackingPlayer = nil
        recBackingChannels = nil
        monEQ = nil
        monCompressor = nil
        monReverb = nil
        monGainMixer = nil
    }

    func processRecording(_ item: RecordingItem, customReferenceTrackID: UUID? = nil) {
        guard !isProcessing else { return }
        stopPlayback()
        invalidatePlaybackCache()

        let rawURL = store.rawMicURL(for: item)
        let cleanURL = store.recordingFolder(for: item.id).appendingPathComponent("clean_vocal.wav")

        let refURL: URL?
        if let customID = customReferenceTrackID,
           let track = backingTracks.first(where: { $0.id == customID }) {
            refURL = store.backingTrackURL(for: track)
        } else if let alignedURL = store.alignedRefURL(for: item), FileManager.default.fileExists(atPath: alignedURL.path) {
            refURL = alignedURL
        } else if let btID = item.backingTrackID,
                  let track = backingTracks.first(where: { $0.id == btID }) {
            refURL = store.backingTrackURL(for: track)
        } else {
            refURL = nil
        }

        let echoConfig = item.settings.echoCancel
        let noiseConfig = item.settings.noiseControl

        isProcessing = true
        processingProgress = 0.02
        processingMessage = refURL != nil ? "Removing echo..." : "Processing..."

        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let output = try KaraokePipeline.processTake(
                    rawMicURL: rawURL,
                    referenceURL: refURL,
                    outputCleanVocalURL: cleanURL,
                    echoConfig: echoConfig,
                    noiseConfig: noiseConfig,
                    progress: { p, msg in
                        Task { @MainActor [weak self] in
                            self?.processingProgress = p
                            self?.processingMessage = msg
                        }
                    }
                )

                await MainActor.run { [weak self] in
                    guard let self = self else { return }
                    if let idx = self.recordings.firstIndex(where: { $0.id == item.id }) {
                        self.recordings[idx].cleanVocalFilename = "clean_vocal.wav"
                        self.recordings[idx].echoStats = output.echoStats
                        self.recordings[idx].waveform = output.waveform
                        self.recordings[idx].durationSeconds = Double(output.cleanVocal.count) / output.sampleRate
                        if let customID = customReferenceTrackID,
                           let track = self.backingTracks.first(where: { $0.id == customID }) {
                            self.recordings[idx].backingTrackID = track.id
                            self.recordings[idx].backingTrackTitle = track.title
                        }
                        if self.selectedRecordingID == item.id {
                            self.playbackDuration = self.recordings[idx].durationSeconds
                            self.selectedWaveformPeak = max(0.08, output.waveform.max() ?? 1.0)
                            self.invalidatePlaybackCache()
                            self.playbackSeekTick &+= 1
                        }
                        self.persistLibraryNow()
                    }
                    self.isProcessing = false
                    self.processingProgress = 1.0
                    self.processingMessage = ""
                }
            } catch {
                await MainActor.run { [weak self] in
                    self?.isProcessing = false
                    self?.processingMessage = ""
                    self?.errorMessage = "Processing failed: \(error.localizedDescription)"
                }
            }
        }
    }

    func reprocessSelectedRecording() {
        guard var item = selectedRecording else { return }
        item.settings = settings
        if let idx = recordings.firstIndex(where: { $0.id == item.id }) {
            recordings[idx].settings = settings
            persistLibraryNow()
        }
        processRecording(item)
    }

    func matchBackingTrackToSelectedRecording(_ track: BackingTrackInfo) {
        guard let item = selectedRecording else { return }
        processRecording(item, customReferenceTrackID: track.id)
    }

    private func invalidatePlaybackCache() {
        cachedRecID = nil
        cachedMode = nil
        cachedVocalMono = nil
        cachedBackingChannels = nil
    }

    private func ensurePlaybackCache(for item: RecordingItem) throws {
        if cachedRecID == item.id && cachedMode == listeningMode && cachedVocalMono != nil {
            return
        }
        let sr = AudioBufferUtils.defaultSampleRate
        let vocalURL = store.cleanVocalURL(for: item) ?? store.rawMicURL(for: item)
        let rawURL = store.rawMicURL(for: item)
        let activeVocalURL = (listeningMode == .originalMic) ? rawURL : vocalURL
        guard FileManager.default.fileExists(atPath: activeVocalURL.path) else {
            cachedVocalMono = []
            cachedBackingChannels = nil
            return
        }
        let vocalLoaded = try AudioBufferUtils.loadAudioFile(url: activeVocalURL, targetSampleRate: sr, forceMono: true)
        var backingCh: [[Float]]? = nil
        if listeningMode == .karaokeMix {
            let backingURL: URL?
            if let btID = item.backingTrackID, let track = backingTracks.first(where: { $0.id == btID }) {
                backingURL = store.backingTrackURL(for: track)
            } else {
                backingURL = store.alignedRefURL(for: item)
            }
            if let bURL = backingURL, FileManager.default.fileExists(atPath: bURL.path) {
                backingCh = try AudioBufferUtils.loadAudioFile(url: bURL, targetSampleRate: sr, forceMono: false).channels
            }
        }
        cachedRecID = item.id
        cachedMode = listeningMode
        cachedVocalMono = vocalLoaded.channels[0]
        cachedBackingChannels = backingCh
        cachedSampleRate = sr
    }

    func togglePlayback() {
        if isPlaying {
            _playbackOffsetSeconds = currentPlaybackTime()
            stopPlayback()
            playbackSeekTick &+= 1
        } else {
            let cur = currentPlaybackTime()
            playSelectedRecording(from: cur >= max(0, playbackDuration - 0.15) ? 0 : cur)
        }
    }

    func seek(to seconds: Double) {
        let clamped = max(0, min(playbackDuration, seconds))
        _playbackOffsetSeconds = clamped
        if isPlaying {
            reschedulePlayingBuffers(from: clamped)
            schedulePlaybackEndTimer(remaining: playbackDuration - clamped)
        } else {
            playbackSeekTick &+= 1
        }
    }

    func skip(by delta: Double) {
        seek(to: currentPlaybackTime() + delta)
    }

    private func schedulePlaybackEndTimer(remaining: Double) {
        pbEndTimer?.invalidate()
        pbEndTimer = nil
        let delay = max(0.05, remaining)
        pbEndTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self = self, self.isPlaying else { return }
                self._playbackOffsetSeconds = self.playbackDuration
                self.stopPlayback()
                self.playbackSeekTick &+= 1
            }
        }
    }

    private func reschedulePlayingBuffers(from startTime: Double) {
        guard let vPlayer = pbVocalPlayer,
              let bPlayer = pbBackingPlayer,
              let vocalMono = cachedVocalMono else { return }

        let sr = cachedSampleRate
        guard let stereoFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sr, channels: 2, interleaved: false) else { return }

        let startFrame = min(vocalMono.count, max(0, Int(startTime * sr)))
        let remainingVocal = vocalMono.count - startFrame

        vPlayer.stop()
        bPlayer.stop()

        if remainingVocal > 0,
           let vBuf = AVAudioPCMBuffer(pcmFormat: stereoFormat, frameCapacity: AVAudioFrameCount(remainingVocal)) {
            vBuf.frameLength = AVAudioFrameCount(remainingVocal)
            vocalMono.withUnsafeBufferPointer { src in
                vBuf.floatChannelData![0].update(from: src.baseAddress! + startFrame, count: remainingVocal)
                vBuf.floatChannelData![1].update(from: src.baseAddress! + startFrame, count: remainingVocal)
            }
            vPlayer.scheduleBuffer(vBuf, at: nil)
            vPlayer.play()
        }

        if listeningMode == .karaokeMix, let backing = cachedBackingChannels, !backing.isEmpty {
            let bCount = backing.map(\.count).min() ?? 0
            let bStart = min(bCount, startFrame)
            let bRem = min(remainingVocal, bCount - bStart)
            if bRem > 0,
               let bBuf = AVAudioPCMBuffer(pcmFormat: stereoFormat, frameCapacity: AVAudioFrameCount(bRem)) {
                bBuf.frameLength = AVAudioFrameCount(bRem)
                backing[0].withUnsafeBufferPointer { srcL in
                    bBuf.floatChannelData![0].update(from: srcL.baseAddress! + bStart, count: bRem)
                }
                let right = backing.count > 1 ? backing[1] : backing[0]
                right.withUnsafeBufferPointer { srcR in
                    bBuf.floatChannelData![1].update(from: srcR.baseAddress! + bStart, count: bRem)
                }
                bPlayer.scheduleBuffer(bBuf, at: nil)
                bPlayer.play()
            }
        }

        _playbackOffsetSeconds = startTime
        _playbackHostTime = CFAbsoluteTimeGetCurrent()
        pbScheduleGeneration += 1
    }

    func playSelectedRecording(from startTime: Double = 0) {
        guard let item = selectedRecording else { return }
        stopPreviewBacking()
        stopPlayback()

        do {
            try ensurePlaybackCache(for: item)
            guard let vocalMono = cachedVocalMono, !vocalMono.isEmpty else { return }
            let sr = cachedSampleRate
            guard let stereoFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sr, channels: 2, interleaved: false) else { return }

            let engine = AVAudioEngine()
            let vocalPlayer = AVAudioPlayerNode()
            let backingPlayer = AVAudioPlayerNode()
            let eq = AVAudioUnitEQ(numberOfBands: 4)
            let comp = AVAudioUnitEffect(audioComponentDescription: VocalChainProcessor.createGentleCompressorDescription())
            let reverb = AVAudioUnitReverb()
            let vocalMixer = AVAudioMixerNode()
            let backingMixer = AVAudioMixerNode()

            engine.attach(vocalPlayer)
            engine.attach(backingPlayer)
            engine.attach(eq)
            engine.attach(comp)
            engine.attach(reverb)
            engine.attach(vocalMixer)
            engine.attach(backingMixer)

            engine.connect(vocalPlayer, to: eq, format: stereoFormat)
            engine.connect(eq, to: comp, format: stereoFormat)
            engine.connect(comp, to: reverb, format: stereoFormat)
            engine.connect(reverb, to: vocalMixer, format: stereoFormat)
            engine.connect(vocalMixer, to: engine.mainMixerNode, format: stereoFormat)

            engine.connect(backingPlayer, to: backingMixer, format: stereoFormat)
            engine.connect(backingMixer, to: engine.mainMixerNode, format: stereoFormat)

            let applyFX = listeningMode != .originalMic
            VocalChainProcessor.configureEQ(eq, enabled: applyFX && settings.vocalFX.vocalPolishEnabled)
            VocalChainProcessor.configureCompressor(comp, enabled: applyFX && settings.vocalFX.vocalPolishEnabled)
            VocalChainProcessor.configureReverb(reverb, preset: applyFX ? settings.vocalFX.reverbPreset : .off, wetMix: applyFX ? settings.vocalFX.reverbMix : 0)

            vocalMixer.outputVolume = settings.vocalFX.vocalGain
            backingMixer.outputVolume = (listeningMode == .karaokeMix) ? settings.vocalFX.backingGain : 0.0

            playbackEngine = engine
            pbVocalPlayer = vocalPlayer
            pbBackingPlayer = backingPlayer
            pbEQ = eq
            pbCompressor = comp
            pbReverb = reverb
            pbVocalMixer = vocalMixer
            pbBackingMixer = backingMixer
            playbackDuration = Double(vocalMono.count) / sr

            try engine.start()
            reschedulePlayingBuffers(from: startTime)
            isPlaying = true
            schedulePlaybackEndTimer(remaining: playbackDuration - startTime)
        } catch {
            errorMessage = "Playback failed: \(error.localizedDescription)"
        }
    }

    func stopPlayback() {
        pbEndTimer?.invalidate()
        pbEndTimer = nil
        playbackEngine?.stop()
        playbackEngine = nil
        pbVocalPlayer = nil
        pbBackingPlayer = nil
        pbEQ = nil
        pbCompressor = nil
        pbReverb = nil
        pbVocalMixer = nil
        pbBackingMixer = nil
        isPlaying = false
    }

    func renameRecording(_ item: RecordingItem, newTitle: String) {
        let trimmed = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let idx = recordings.firstIndex(where: { $0.id == item.id }) else { return }
        recordings[idx].title = trimmed
        persistLibraryNow()
    }

    func deleteRecording(_ item: RecordingItem) {
        if selectedRecordingID == item.id {
            stopPlayback()
            invalidatePlaybackCache()
        }
        store.deleteRecording(item)
        recordings.removeAll { $0.id == item.id }
        if selectedRecordingID == item.id {
            selectedRecordingID = recordings.first?.id
            if let next = selectedRecording {
                settings = next.settings
                playbackDuration = next.durationSeconds
                selectedWaveformPeak = max(0.08, next.waveform.max() ?? 1.0)
                _playbackOffsetSeconds = 0
            } else {
                playbackDuration = 0
                _playbackOffsetSeconds = 0
                selectedWaveformPeak = 1.0
            }
            playbackSeekTick &+= 1
        }
        persistLibraryNow()
    }

    func revealInFinder(_ item: RecordingItem) {
        NSWorkspace.shared.open(store.recordingFolder(for: item.id))
    }

    func exportSelected(includeBacking: Bool, asM4A: Bool) {
        guard let item = selectedRecording else { return }

        let panel = NSSavePanel()
        let ext = asM4A ? "m4a" : "wav"
        let suffix = includeBacking ? "Karaoke Mix" : "Clean Vocal"
        panel.nameFieldStringValue = "\(item.title) - \(suffix).\(ext)"
        panel.allowedContentTypes = asM4A ? [.mpeg4Audio] : [.wav]

        guard panel.runModal() == .OK, let destURL = panel.url else { return }

        let vocalURL = store.cleanVocalURL(for: item) ?? store.rawMicURL(for: item)
        let backingURL: URL? = includeBacking ? item.backingTrackID.flatMap { btID in
            backingTracks.first(where: { $0.id == btID }).map { store.backingTrackURL(for: $0) }
        } : nil
        let fxSettings = settings.vocalFX

        isProcessing = true
        processingProgress = 0.2
        processingMessage = "Exporting..."

        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let vocalLoaded = try AudioBufferUtils.loadAudioFile(url: vocalURL, forceMono: true)
                let backingChannels: [[Float]]?
                if let bURL = backingURL, FileManager.default.fileExists(atPath: bURL.path) {
                    backingChannels = try AudioBufferUtils.loadAudioFile(url: bURL, targetSampleRate: vocalLoaded.sampleRate, forceMono: false).channels
                } else {
                    backingChannels = nil
                }

                let rendered = try VocalChainProcessor.renderOfflineMix(
                    vocalMono: vocalLoaded.channels[0],
                    backingChannels: backingChannels,
                    sampleRate: vocalLoaded.sampleRate,
                    settings: fxSettings,
                    includeVocal: true,
                    includeBacking: includeBacking && backingChannels != nil
                )
                try AudioBufferUtils.writeAudioFile(url: destURL, channels: rendered, sampleRate: vocalLoaded.sampleRate, asM4A: asM4A)

                await MainActor.run { [weak self] in
                    self?.isProcessing = false
                    self?.processingMessage = ""
                    NSWorkspace.shared.activateFileViewerSelecting([destURL])
                }
            } catch {
                await MainActor.run { [weak self] in
                    self?.isProcessing = false
                    self?.processingMessage = ""
                    self?.errorMessage = "Export failed: \(error.localizedDescription)"
                }
            }
        }
    }

    private func schedulePersistLibrary() {
        persistWorkItem?.cancel()
        let recsSnapshot = recordings
        let tracksSnapshot = backingTracks
        let storeRef = store
        let item = DispatchWorkItem {
            storeRef.saveState(recordings: recsSnapshot, backingTracks: tracksSnapshot)
        }
        persistWorkItem = item
        persistQueue.asyncAfter(deadline: .now() + 0.45, execute: item)
    }

    private func persistLibraryNow() {
        persistWorkItem?.cancel()
        let recsSnapshot = recordings
        let tracksSnapshot = backingTracks
        let storeRef = store
        persistQueue.async {
            storeRef.saveState(recordings: recsSnapshot, backingTracks: tracksSnapshot)
        }
    }
}
