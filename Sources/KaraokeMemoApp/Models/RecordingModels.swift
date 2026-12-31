import Foundation
import KaraokeDSP

enum ListeningMode: String, CaseIterable, Identifiable {
    case karaokeMix = "Karaoke Mix"
    case cleanVocal = "Clean Vocal"
    case originalMic = "Original Mic"

    var id: String { rawValue }
}

struct BackingTrackInfo: Codable, Identifiable, Equatable, Sendable {
    var id: UUID
    var title: String

    var storedFilename: String
    var durationSeconds: Double
    var sampleRate: Double
    var importedAt: Date

    var formattedDuration: String {
        RecordingItem.formatDuration(durationSeconds)
    }
}

struct AudioProcessingSettings: Codable, Equatable, Sendable {
    var vocalFX: VocalFXSettings = VocalFXSettings()
    var noiseControl: NoiseControlConfig = NoiseControlConfig()
    var echoCancel: EchoCancelConfig = EchoCancelConfig()
    var playBackingTrackWhileRecording: Bool = true
    var liveMonitorEnabled: Bool = false
}

struct RecordingItem: Codable, Identifiable, Equatable, Sendable {
    var id: UUID
    var title: String
    var createdAt: Date
    var durationSeconds: Double

    var rawMicFilename: String

    var alignedRefFilename: String?

    var cleanVocalFilename: String?

    var backingTrackID: UUID?
    var backingTrackTitle: String?

    var waveform: [Float]

    var echoStats: EchoCancelStats?

    var settings: AudioProcessingSettings

    var formattedDuration: String {
        Self.formatDuration(durationSeconds)
    }

    var formattedDate: String {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .short
        let rel = formatter.localizedString(for: createdAt, relativeTo: Date())
        let timeFmt = DateFormatter()
        timeFmt.timeStyle = .short
        return "\(rel) · \(timeFmt.string(from: createdAt))"
    }

    static func formatDuration(_ seconds: Double) -> String {
        guard seconds.isFinite && seconds >= 0 else { return "0:00" }
        let total = Int(seconds.rounded(.down))
        let m = total / 60
        let s = total % 60
        return String(format: "%d:%02d", m, s)
    }

    static func formatTimestamp(_ seconds: Double) -> String {
        guard seconds.isFinite && seconds >= 0 else { return "00:00.0" }
        let mins = Int(seconds) / 60
        let secs = Int(seconds) % 60
        let tenths = Int((seconds - floor(seconds)) * 10)
        return String(format: "%02d:%02d.%d", mins, secs, tenths)
    }

    static func formatTimecodeHundredths(_ seconds: Double) -> String {
        guard seconds.isFinite && seconds >= 0 else { return "00:00.00" }
        let mins = Int(seconds) / 60
        let secs = Int(seconds) % 60
        let hundredths = Int((seconds - floor(seconds)) * 100)
        return String(format: "%02d:%02d.%02d", mins, secs, hundredths)
    }
}
