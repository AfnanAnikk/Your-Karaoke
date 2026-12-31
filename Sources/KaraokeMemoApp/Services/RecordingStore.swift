import AVFoundation
import Foundation
import KaraokeDSP

final class RecordingStore: @unchecked Sendable {
    let baseDirectory: URL
    let recordingsDirectory: URL
    let backingTracksDirectory: URL
    private let metadataURL: URL
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    struct PersistedState: Codable {
        var recordings: [RecordingItem]
        var backingTracks: [BackingTrackInfo]
    }

    init() {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        self.baseDirectory = appSupport.appendingPathComponent("KaraokeMemo", isDirectory: true)
        self.recordingsDirectory = baseDirectory.appendingPathComponent("Recordings", isDirectory: true)
        self.backingTracksDirectory = baseDirectory.appendingPathComponent("BackingTracks", isDirectory: true)
        self.metadataURL = baseDirectory.appendingPathComponent("library.json")

        try? FileManager.default.createDirectory(at: recordingsDirectory, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: backingTracksDirectory, withIntermediateDirectories: true)

        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        decoder.dateDecodingStrategy = .iso8601
    }

    func loadState() -> PersistedState {
        guard let data = try? Data(contentsOf: metadataURL),
              let state = try? decoder.decode(PersistedState.self, from: data) else {
            return PersistedState(recordings: [], backingTracks: [])
        }
        return state
    }

    func saveState(recordings: [RecordingItem], backingTracks: [BackingTrackInfo]) {
        let state = PersistedState(recordings: recordings, backingTracks: backingTracks)
        guard let data = try? encoder.encode(state) else { return }
        try? data.write(to: metadataURL, options: .atomic)
    }

    func recordingFolder(for id: UUID) -> URL {
        let url = recordingsDirectory.appendingPathComponent(id.uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    func rawMicURL(for item: RecordingItem) -> URL {
        recordingFolder(for: item.id).appendingPathComponent(item.rawMicFilename)
    }

    func alignedRefURL(for item: RecordingItem) -> URL? {
        guard let name = item.alignedRefFilename else { return nil }
        return recordingFolder(for: item.id).appendingPathComponent(name)
    }

    func cleanVocalURL(for item: RecordingItem) -> URL? {
        guard let name = item.cleanVocalFilename else { return nil }
        return recordingFolder(for: item.id).appendingPathComponent(name)
    }

    func backingTrackURL(for track: BackingTrackInfo) -> URL {
        backingTracksDirectory.appendingPathComponent(track.storedFilename)
    }

    func importBackingTrack(from sourceURL: URL) throws -> BackingTrackInfo {
        let id = UUID()
        let ext = sourceURL.pathExtension.isEmpty ? "mp3" : sourceURL.pathExtension.lowercased()
        let title = sourceURL.deletingPathExtension().lastPathComponent
        let storedFilename = "\(id.uuidString).\(ext)"
        let destURL = backingTracksDirectory.appendingPathComponent(storedFilename)

        let didAccess = sourceURL.startAccessingSecurityScopedResource()
        defer { if didAccess { sourceURL.stopAccessingSecurityScopedResource() } }

        try FileManager.default.copyItem(at: sourceURL, to: destURL)

        let audioFile = try AVAudioFile(forReading: destURL)
        let sr = audioFile.processingFormat.sampleRate
        let duration = sr > 0 ? Double(audioFile.length) / sr : 0

        return BackingTrackInfo(
            id: id,
            title: title,
            storedFilename: storedFilename,
            durationSeconds: duration,
            sampleRate: sr > 0 ? sr : AudioBufferUtils.defaultSampleRate,
            importedAt: Date()
        )
    }

    func deleteRecording(_ item: RecordingItem) {
        let folder = recordingsDirectory.appendingPathComponent(item.id.uuidString, isDirectory: true)
        try? FileManager.default.removeItem(at: folder)
    }

    func deleteBackingTrack(_ track: BackingTrackInfo) {
        let url = backingTrackURL(for: track)
        try? FileManager.default.removeItem(at: url)
    }
}
