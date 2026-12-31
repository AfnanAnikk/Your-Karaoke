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

private final class RecordingTapState: @unchecked Sendable {
    private let lock = NSLock()
    private var _isRecording = false
    private var _isPaused = false
    private var _gateEnabled = true
    private var _gateThresholdDB: Float = -42.0
    private var _lastUIUpdate: CFAbsoluteTime = 0

    func setRecording(_ active: Bool, paused: Bool) {
        lock.lock()
        _isRecording = active
        _isPaused = paused
        lock.unlock()
    }

    func updateGate(enabled: Bool, thresholdDB: Float) {
        lock.lock()
        _gateEnabled = enabled
        _gateThresholdDB = thresholdDB
        lock.unlock()
    }

    func snapshot() -> (isRecording: Bool, isPaused: Bool, gateEnabled: Bool, gateThresholdDB: Float) {
        lock.lock()
        let res = (_isRecording, _isPaused, _gateEnabled, _gateThresholdDB)
        lock.unlock()
        return res
    }

    func shouldSendUIUpdate(minInterval: Double = 0.04) -> Bool {
        let now = CFAbsoluteTimeGetCurrent()
        lock.lock()
        let ok = (now - _lastUIUpdate) >= minInterval
        if ok { _lastUIUpdate = now }
        lock.unlock()
        return ok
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
    @Published var recordingElapsed: Double = 0
    @Published var liveLevels: [Float] = Array(repeating: 0, count: 80)
    @Published var liveInputLevelDB: Float = -60
    @Published var liveGateOpen = false
    @Published var liveBackingActive = false

    @Published var isPreviewingBacking = false

    @Published var isPlaying = false
    @Published var playbackTime: Double = 0
    @Published var playbackDuration: Double = 0

    @Published var isProcessing = false
    @Published var processingProgress: Double = 0
    @Published var processingMessage: String = ""
    @Published var statusMessage: String?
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
    private var pbVocalBuffer: AVAudioPCMBuffer?
    private var pbBackingBuffer: AVAudioPCMBuffer?
    private var pbRawBuffer: AVAudioPCMBuffer?
    private var pbStartOffsetSeconds: Double = 0
    private var pbStartHostTime: Date = Date()
    private var pbTimer: Timer?

    private var monEQ: AVAudioUnitEQ?
    private var monCompressor: AVAudioUnitEffect?
    private var monReverb: AVAudioUnitReverb?
    private var monGainMixer: AVAudioMixerNode?

    private var currentTakeID: UUID?
    private var currentRawMicFile: AVAudioFile?
    private var currentRefFile: AVAudioFile?
    private var currentTakeFrames: Int64 = 0
    private var currentTakeSampleRate: Double = AudioBufferUtils.defaultSampleRate
    private let refQueue = SampleReferenceQueue()
    private let tapState = RecordingTapState()
    private let liveGate = RealtimeNoiseGate()
    private var recTimer: Timer?
    private var recStartDate: Date?
    private var recAccumulated: Double = 0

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
                Task { @MainActor in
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
        selectedRecordingID = item.id
        settings = item.settings
        playbackTime = 0
        playbackDuration = item.durationSeconds
        listeningMode = item.backingTrackID != nil ? .karaokeMix : .cleanVocal
        if let btID = item.backingTrackID, backingTracks.contains(where: { $0.id == btID }) {
            activeBackingTrackID = btID
        }
    }

    func applySettingsChange() {

        if let idx = recordings.firstIndex(where: { $0.id == selectedRecordingID }) {
            recordings[idx].settings = settings
            persistLibrary()
        }

        if let eq = pbEQ {
            VocalChainProcessor.configureEQ(eq, enabled: settings.vocalFX.vocalPolishEnabled)
        }
        if let comp = pbCompressor {
            VocalChainProcessor.configureCompressor(comp, enabled: settings.vocalFX.vocalPolishEnabled)
        }
        if let reverb = pbReverb {
            VocalChainProcessor.configureReverb(reverb, preset: settings.vocalFX.reverbPreset, wetMix: settings.vocalFX.reverbMix)
        }
        if let vMix = pbVocalMixer {
            vMix.outputVolume = listeningMode == .originalMic ? 0.0 : settings.vocalFX.vocalGain
        }
        if let bMix = pbBackingMixer {
            bMix.outputVolume = listeningMode == .karaokeMix ? settings.vocalFX.backingGain : 0.0
        }

        tapState.updateGate(
            enabled: settings.noiseControl.gateEnabled,
            thresholdDB: settings.noiseControl.gateThresholdDB
        )

        if let eq = monEQ {
            VocalChainProcessor.configureEQ(eq, enabled: settings.vocalFX.vocalPolishEnabled)
        }
        if let comp = monCompressor {
            VocalChainProcessor.configureCompressor(comp, enabled: settings.vocalFX.vocalPolishEnabled)
        }
        if let reverb = monReverb {
            VocalChainProcessor.configureReverb(reverb, preset: settings.vocalFX.reverbPreset, wetMix: settings.vocalFX.reverbMix)
        }
        if let monGain = monGainMixer {
            monGain.outputVolume = settings.liveMonitorEnabled ? min(1.0, settings.vocalFX.vocalGain) : 0.0
        }
    }

    func setListeningMode(_ mode: ListeningMode) {
        listeningMode = mode
        if isPlaying {
            let t = playbackTime
            stopPlayback()
            playSelectedRecording(from: t)
        }
    }

    func importBackingTrack(url: URL) {
        do {
            let track = try store.importBackingTrack(from: url)
            backingTracks.insert(track, at: 0)
            activeBackingTrackID = track.id
            persistLibrary()
            statusMessage = "Imported \"\(track.title)\""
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
        persistLibrary()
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
            errorMessage = "No active microphone input format found. Check your selected input device."
            return
        }

        do {
            currentRawMicFile = try AVAudioFile(forWriting: rawMicURL, settings: monoFormat.settings, commonFormat: .pcmFormatFloat32, interleaved: false)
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

        VocalChainProcessor.configureEQ(eq, enabled: settings.vocalFX.vocalPolishEnabled)
        VocalChainProcessor.configureCompressor(comp, enabled: settings.vocalFX.vocalPolishEnabled)
        VocalChainProcessor.configureReverb(reverb, preset: settings.vocalFX.reverbPreset, wetMix: settings.vocalFX.reverbMix)
        monMixer.outputVolume = settings.liveMonitorEnabled ? min(1.0, settings.vocalFX.vocalGain) : 0.0

        self.monEQ = eq
        self.monCompressor = comp
        self.monReverb = reverb
        self.monGainMixer = monMixer

        refQueue.reset()
        tapState.updateGate(
            enabled: settings.noiseControl.gateEnabled,
            thresholdDB: settings.noiseControl.gateThresholdDB
        )
        let useBacking = settings.playBackingTrackWhileRecording && activeBackingTrack != nil
        var backingPlayer: AVAudioPlayerNode?
        var refFile: AVAudioFile?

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

        self.currentRefFile = refFile
        self.currentTakeID = takeID
        self.currentTakeFrames = 0
        self.liveLevels = Array(repeating: 0, count: 80)
        self.liveBackingActive = backingPlayer != nil

        let rawFile = currentRawMicFile
        let rFile = currentRefFile
        let queue = self.refQueue
        let state = self.tapState
        let gate = RealtimeNoiseGate(sampleRate: sampleRate)

        inputNode.installTap(onBus: 0, bufferSize: 1024, format: nil) { [weak self] buffer, _ in
            let snap = state.snapshot()
            let n = Int(buffer.frameLength)
            guard n > 0, let data = buffer.floatChannelData else { return }

            var mono = [Float](repeating: 0, count: n)
            let chCount = Int(buffer.format.channelCount)
            if chCount == 1 {
                mono.withUnsafeMutableBufferPointer { dst in
                    dst.baseAddress!.update(from: data[0], count: n)
                }
            } else {
                let scale = 1.0 / Float(chCount)
                for ch in 0..<chCount {
                    for i in 0..<n { mono[i] += data[ch][i] * scale }
                }
            }

            var meterCopy = mono
            let rmsVal = AudioBufferUtils.rms(meterCopy)
            let db = AudioBufferUtils.linearToDB(rmsVal)
            meterCopy.withUnsafeMutableBufferPointer { ptr in
                gate.processBlock(ptr.baseAddress!, frameCount: n, enabled: snap.gateEnabled, thresholdDB: snap.gateThresholdDB)
            }
            let gateOpen = gate.isGateOpen
            let peak = meterCopy.map { abs($0) }.max() ?? 0

            if snap.isRecording && !snap.isPaused {
                if let mBuf = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: AVAudioFrameCount(n)) {
                    mBuf.frameLength = AVAudioFrameCount(n)
                    mono.withUnsafeBufferPointer { src in
                        mBuf.floatChannelData![0].update(from: src.baseAddress!, count: n)
                    }
                    try? rawFile?.write(from: mBuf)
                }

                if let rFile = rFile {
                    let refChunk = queue.pop(count: n)
                    if let rBuf = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: AVAudioFrameCount(n)) {
                        rBuf.frameLength = AVAudioFrameCount(n)
                        refChunk.withUnsafeBufferPointer { src in
                            rBuf.floatChannelData![0].update(from: src.baseAddress!, count: n)
                        }
                        try? rFile.write(from: rBuf)
                    }
                }
            }

            if snap.isRecording && state.shouldSendUIUpdate(minInterval: 0.04) {
                let isPaused = snap.isPaused
                Task { @MainActor [weak self] in
                    guard let self = self, self.isRecording else { return }
                    self.liveInputLevelDB = db
                    self.liveGateOpen = gateOpen
                    if !isPaused {
                        self.currentTakeFrames += Int64(n)
                        self.liveLevels.removeFirst()
                        self.liveLevels.append(min(1.0, peak * 2.4))
                    }
                }
            }
        }

        do {
            tapState.setRecording(true, paused: false)
            try engine.start()
            backingPlayer?.play()
            recordEngine = engine
            isRecording = true
            isRecordingPaused = false
            recAccumulated = 0
            recStartDate = Date()
            recordingElapsed = 0

            recTimer?.invalidate()
            recTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self = self, self.isRecording, !self.isRecordingPaused, let start = self.recStartDate else { return }
                    self.recordingElapsed = self.recAccumulated + Date().timeIntervalSince(start)
                }
            }
        } catch {
            tapState.setRecording(false, paused: false)
            errorMessage = "Could not start audio engine: \(error.localizedDescription)"
            cleanupRecordEngine()
            try? FileManager.default.removeItem(at: folder)
        }
    }

    func togglePauseRecording() {
        guard isRecording else { return }
        if isRecordingPaused {
            isRecordingPaused = false
            tapState.setRecording(true, paused: false)
            recStartDate = Date()
        } else {
            if let start = recStartDate {
                recAccumulated += Date().timeIntervalSince(start)
            }
            recStartDate = nil
            isRecordingPaused = true
            tapState.setRecording(true, paused: true)
        }
    }

    func stopRecording() {
        guard isRecording, let takeID = currentTakeID else { return }
        let finalDuration = max(0.1, recordingElapsed)
        let hadRef = currentRefFile != nil
        let usedBacking = (settings.playBackingTrackWhileRecording ? activeBackingTrack : nil)
        let takeSettings = settings

        isRecording = false
        isRecordingPaused = false
        tapState.setRecording(false, paused: false)
        liveBackingActive = false
        recTimer?.invalidate()
        recTimer = nil

        cleanupRecordEngine()

        let count = recordings.count + 1
        let defaultTitle: String
        if let bt = usedBacking {
            defaultTitle = "\(bt.title) — Take \(count)"
        } else {
            defaultTitle = "Karaoke Take \(count)"
        }

        let item = RecordingItem(
            id: takeID,
            title: defaultTitle,
            createdAt: Date(),
            durationSeconds: finalDuration,
            rawMicFilename: "mic_raw.caf",
            alignedRefFilename: hadRef ? "ref_aligned.caf" : nil,
            cleanVocalFilename: nil,
            backingTrackID: usedBacking?.id,
            backingTrackTitle: usedBacking?.title,
            waveform: liveLevels,
            echoStats: nil,
            settings: takeSettings
        )

        recordings.insert(item, at: 0)
        selectedRecordingID = item.id
        listeningMode = usedBacking != nil ? .karaokeMix : .cleanVocal
        persistLibrary()

        processRecording(item)
    }

    private func cleanupRecordEngine() {
        if let engine = recordEngine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
        recordEngine = nil
        currentRawMicFile = nil
        currentRefFile = nil
        monEQ = nil
        monCompressor = nil
        monReverb = nil
        monGainMixer = nil
    }

    func processRecording(_ item: RecordingItem, customReferenceTrackID: UUID? = nil) {
        guard !isProcessing else { return }
        stopPlayback()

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
        processingMessage = refURL != nil ? "Analyzing backing track echo..." : "Polishing vocal take..."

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
                        }
                        self.persistLibrary()
                    }
                    self.isProcessing = false
                    self.processingProgress = 1.0
                    self.processingMessage = ""
                    if let stats = output.echoStats, stats.wasApplied {
                        self.statusMessage = String(format: "Echo cancelled: %.1f dB (delay %.0f ms)", stats.totalERLEdB, stats.alignment.delayMs)
                    } else {
                        self.statusMessage = "Vocal take ready!"
                    }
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
            persistLibrary()
        }
        processRecording(item)
    }

    func matchBackingTrackToSelectedRecording(_ track: BackingTrackInfo) {
        guard let item = selectedRecording else { return }
        processRecording(item, customReferenceTrackID: track.id)
    }

    func togglePlayback() {
        if isPlaying {
            stopPlayback()
        } else {
            playSelectedRecording(from: playbackTime >= max(0, playbackDuration - 0.15) ? 0 : playbackTime)
        }
    }

    func seek(to seconds: Double) {
        let clamped = max(0, min(playbackDuration, seconds))
        playbackTime = clamped
        if isPlaying {
            stopPlayback()
            playSelectedRecording(from: clamped)
        }
    }

    func skip(by delta: Double) {
        seek(to: playbackTime + delta)
    }

    func playSelectedRecording(from startTime: Double = 0) {
        guard let item = selectedRecording else { return }
        stopPreviewBacking()
        stopPlayback()

        let sr = AudioBufferUtils.defaultSampleRate
        guard let stereoFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sr, channels: 2, interleaved: false) else { return }

        do {
            let vocalURL = store.cleanVocalURL(for: item) ?? store.rawMicURL(for: item)
            let rawURL = store.rawMicURL(for: item)

            let activeVocalURL = (listeningMode == .originalMic) ? rawURL : vocalURL
            guard FileManager.default.fileExists(atPath: activeVocalURL.path) else { return }

            let vocalLoaded = try AudioBufferUtils.loadAudioFile(url: activeVocalURL, targetSampleRate: sr, forceMono: true)
            let vocalMono = vocalLoaded.channels[0]
            let startFrame = min(vocalMono.count, max(0, Int(startTime * sr)))
            let remainingVocal = vocalMono.count - startFrame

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

            if remainingVocal > 0,
               let vBuf = AVAudioPCMBuffer(pcmFormat: stereoFormat, frameCapacity: AVAudioFrameCount(remainingVocal)) {
                vBuf.frameLength = AVAudioFrameCount(remainingVocal)
                vocalMono.withUnsafeBufferPointer { src in
                    vBuf.floatChannelData![0].update(from: src.baseAddress! + startFrame, count: remainingVocal)
                    vBuf.floatChannelData![1].update(from: src.baseAddress! + startFrame, count: remainingVocal)
                }
                vocalPlayer.scheduleBuffer(vBuf, at: nil)
                self.pbVocalBuffer = vBuf
            }

            if listeningMode == .karaokeMix {
                let backingURL: URL?
                if let btID = item.backingTrackID, let track = backingTracks.first(where: { $0.id == btID }) {
                    backingURL = store.backingTrackURL(for: track)
                } else {
                    backingURL = store.alignedRefURL(for: item)
                }

                if let bURL = backingURL, FileManager.default.fileExists(atPath: bURL.path) {
                    let bLoaded = try AudioBufferUtils.loadAudioFile(url: bURL, targetSampleRate: sr, forceMono: false)
                    let bCount = bLoaded.channels.map(\.count).min() ?? 0
                    let bStart = min(bCount, startFrame)
                    let bRem = min(remainingVocal, bCount - bStart)
                    if bRem > 0,
                       let bBuf = AVAudioPCMBuffer(pcmFormat: stereoFormat, frameCapacity: AVAudioFrameCount(bRem)) {
                        bBuf.frameLength = AVAudioFrameCount(bRem)
                        bLoaded.channels[0].withUnsafeBufferPointer { srcL in
                            bBuf.floatChannelData![0].update(from: srcL.baseAddress! + bStart, count: bRem)
                        }
                        let right = bLoaded.channels.count > 1 ? bLoaded.channels[1] : bLoaded.channels[0]
                        right.withUnsafeBufferPointer { srcR in
                            bBuf.floatChannelData![1].update(from: srcR.baseAddress! + bStart, count: bRem)
                        }
                        backingPlayer.scheduleBuffer(bBuf, at: nil)
                        self.pbBackingBuffer = bBuf
                    }
                }
            }

            try engine.start()
            vocalPlayer.play()
            if listeningMode == .karaokeMix && pbBackingBuffer != nil {
                backingPlayer.play()
            }

            playbackEngine = engine
            pbVocalPlayer = vocalPlayer
            pbBackingPlayer = backingPlayer
            pbEQ = eq
            pbCompressor = comp
            pbReverb = reverb
            pbVocalMixer = vocalMixer
            pbBackingMixer = backingMixer
            pbStartOffsetSeconds = startTime
            pbStartHostTime = Date()
            playbackDuration = Double(vocalMono.count) / sr
            isPlaying = true

            pbTimer?.invalidate()
            pbTimer = Timer.scheduledTimer(withTimeInterval: 0.04, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    guard let self = self, self.isPlaying else { return }
                    let t = self.pbStartOffsetSeconds + Date().timeIntervalSince(self.pbStartHostTime)
                    if t >= self.playbackDuration {
                        self.playbackTime = self.playbackDuration
                        self.stopPlayback()
                    } else {
                        self.playbackTime = t
                    }
                }
            }
        } catch {
            errorMessage = "Playback failed: \(error.localizedDescription)"
        }
    }

    func stopPlayback() {
        pbTimer?.invalidate()
        pbTimer = nil
        playbackEngine?.stop()
        playbackEngine = nil
        pbVocalPlayer = nil
        pbBackingPlayer = nil
        pbEQ = nil
        pbCompressor = nil
        pbReverb = nil
        pbVocalMixer = nil
        pbBackingMixer = nil
        pbVocalBuffer = nil
        pbBackingBuffer = nil
        pbRawBuffer = nil
        isPlaying = false
    }

    func renameRecording(_ item: RecordingItem, newTitle: String) {
        let trimmed = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let idx = recordings.firstIndex(where: { $0.id == item.id }) else { return }
        recordings[idx].title = trimmed
        persistLibrary()
    }

    func deleteRecording(_ item: RecordingItem) {
        if selectedRecordingID == item.id {
            stopPlayback()
        }
        store.deleteRecording(item)
        recordings.removeAll { $0.id == item.id }
        if selectedRecordingID == item.id {
            selectedRecordingID = recordings.first?.id
            if let next = selectedRecording {
                settings = next.settings
                playbackDuration = next.durationSeconds
            } else {
                playbackDuration = 0
                playbackTime = 0
            }
        }
        persistLibrary()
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
        processingMessage = "Rendering \(suffix)..."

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
                    self?.statusMessage = "Exported \(destURL.lastPathComponent)"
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

    private func persistLibrary() {
        store.saveState(recordings: recordings, backingTracks: backingTracks)
    }
}
