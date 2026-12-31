import SwiftUI

struct RecordingStageView: View {
    @ObservedObject var controller: AudioStudioController
    @Binding var showTools: Bool

    var body: some View {
        VStack(spacing: 0) {

            ZStack {
                if controller.isRecording {
                    ZoomedWaveformView(
                        levels: controller.liveLevels,
                        duration: max(1, controller.recordingElapsed),
                        currentTime: controller.recordingElapsed,
                        isLive: true,
                        isPaused: controller.isRecordingPaused,
                        gateOpen: controller.liveGateOpen
                    )
                } else if let rec = controller.selectedRecording {
                    ZoomedWaveformView(
                        levels: rec.waveform.isEmpty ? Array(repeating: 0.04, count: 120) : rec.waveform,
                        duration: max(0.01, controller.playbackDuration),
                        currentTime: controller.playbackTime,
                        isLive: false,
                        isPaused: false,
                        gateOpen: true,
                        onSeek: { sec in
                            controller.seek(to: sec)
                        }
                    )
                } else {
                    ZStack {
                        Color(nsColor: .init(calibratedWhite: 0.20, alpha: 1.0))
                        VStack(spacing: 8) {
                            Image(systemName: "waveform")
                                .font(.system(size: 38, weight: .ultraLight))
                                .foregroundStyle(.white.opacity(0.4))
                            Text(controller.activeBackingTrack != nil
                                 ? "Hit the red button to sing with \"\(controller.activeBackingTrack!.title)\""
                                 : "Hit the red button at the bottom left to record")
                                .font(.callout)
                                .foregroundStyle(.white.opacity(0.55))
                        }
                    }
                }

                if controller.isProcessing {
                    VStack(spacing: 10) {
                        ProgressView(value: controller.processingProgress, total: 1.0)
                            .progressViewStyle(.linear)
                            .frame(width: 220)
                        Text(controller.processingMessage)
                            .font(.callout.weight(.medium))
                    }
                    .padding(.horizontal, 24)
                    .padding(.vertical, 16)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                    .shadow(color: .black.opacity(0.25), radius: 14, y: 6)
                }
            }
            .frame(minHeight: 140, maxHeight: .infinity)

            VStack(spacing: 10) {
                if let rec = controller.selectedRecording, !controller.isRecording {
                    OverviewMinimapView(
                        levels: rec.waveform.isEmpty ? Array(repeating: 0.04, count: 120) : rec.waveform,
                        duration: max(0.01, controller.playbackDuration),
                        currentTime: controller.playbackTime,
                        onSeek: { sec in
                            controller.seek(to: sec)
                        }
                    )
                    .padding(.horizontal, 26)
                    .padding(.top, 12)
                } else {
                    Spacer().frame(height: 8)
                }

                statusStrip

                Text(RecordingItem.formatTimecodeHundredths(
                    controller.isRecording ? controller.recordingElapsed : controller.playbackTime
                ))
                .font(.system(size: 28, weight: .semibold, design: .rounded).monospacedDigit())
                .foregroundStyle(controller.isRecording ? Color(red: 1.0, green: 0.29, blue: 0.25) : .white)

                HStack(spacing: 32) {
                    Button {
                        controller.skip(by: -15)
                    } label: {
                        Image(systemName: "gobackward.15")
                            .font(.system(size: 19, weight: .medium))
                            .foregroundStyle(.white.opacity(0.88))
                    }
                    .buttonStyle(.plain)
                    .disabled(controller.isRecording || controller.selectedRecording == nil || controller.isProcessing)

                    Button {
                        if controller.isRecording {
                            controller.togglePauseRecording()
                        } else {
                            controller.togglePlayback()
                        }
                    } label: {
                        Image(systemName: controller.isRecording
                              ? (controller.isRecordingPaused ? "play.fill" : "pause.fill")
                              : (controller.isPlaying ? "pause.fill" : "play.fill"))
                            .font(.system(size: 24, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 38, height: 30)
                    }
                    .buttonStyle(.plain)
                    .disabled(!controller.isRecording && (controller.selectedRecording == nil || controller.isProcessing))
                    .keyboardShortcut(.space, modifiers: [])

                    Button {
                        controller.skip(by: 15)
                    } label: {
                        Image(systemName: "goforward.15")
                            .font(.system(size: 19, weight: .medium))
                            .foregroundStyle(.white.opacity(0.88))
                    }
                    .buttonStyle(.plain)
                    .disabled(controller.isRecording || controller.selectedRecording == nil || controller.isProcessing)
                }

                if let rec = controller.selectedRecording, rec.backingTrackID != nil, !controller.isRecording {
                    Picker("Listening Mode", selection: Binding(
                        get: { controller.listeningMode },
                        set: { controller.setListeningMode($0) }
                    )) {
                        ForEach(ListeningMode.allCases) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(maxWidth: 300)
                }
            }
            .padding(.bottom, showTools ? 12 : 18)

            if showTools {
                Divider().opacity(0.45)
                ViewThatFits(in: .vertical) {
                    ControlsBarView(controller: controller)
                        .frame(minHeight: 126, alignment: .center)
                    ScrollView {
                        ControlsBarView(controller: controller)
                    }
                    .frame(minHeight: 126, maxHeight: 240)
                }
                .background(Color(nsColor: .init(calibratedWhite: 0.135, alpha: 1.0)))
            }
        }
        .background(Color(nsColor: .init(calibratedWhite: 0.115, alpha: 1.0)))
    }

    @ViewBuilder
    private var statusStrip: some View {
        if controller.isRecording {
            HStack(spacing: 12) {
                Text(controller.liveBackingActive
                     ? "Playing \"\(controller.activeBackingTrack?.title ?? "")\" · Auto Echo Cancel"
                     : "Recording Voice Memo")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Toggle(isOn: Binding(
                    get: { controller.settings.liveMonitorEnabled },
                    set: {
                        controller.settings.liveMonitorEnabled = $0
                        controller.applySettingsChange()
                    }
                )) {
                    Label("Monitor", systemImage: "headphones")
                        .font(.caption2)
                }
                .toggleStyle(.checkbox)
                .controlSize(.mini)
            }
        } else if let rec = controller.selectedRecording, let stats = rec.echoStats, stats.wasApplied {
            HStack(spacing: 6) {
                Image(systemName: "checkmark.seal.fill")
                    .foregroundStyle(.green)
                Text(String(
                    format: "Echo Cancelled %.1f dB · Delay %.0f ms%@",
                    stats.totalERLEdB,
                    stats.alignment.delayMs,
                    abs(stats.alignment.driftPPM) >= 2.0 ? String(format: " · Drift %+.0f ppm", stats.alignment.driftPPM) : ""
                ))
            }
            .font(.caption2.weight(.medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 10)
            .padding(.vertical, 3)
            .background(Color.green.opacity(0.14), in: Capsule())
        } else if let msg = controller.statusMessage {
            Text(msg)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }
}
