import SwiftUI

struct RecordingStageView: View {
    @ObservedObject var controller: AudioStudioController
    @Binding var showTools: Bool

    var body: some View {
        GeometryReader { stageGeo in
            let isCompact = stageGeo.size.width < 820
            VStack(spacing: 0) {
            ZStack {
                if controller.isRecording {
                    if controller.isRecordingPaused {
                        let elapsed = controller.liveRecordingElapsed()
                        let displayTime = max(0, min(elapsed, controller.pausedScrubTime ?? elapsed))
                        let centerBar = Int((displayTime * controller.liveBarsPerSecond).rounded())
                        let halfBars = Int((6.0 * controller.liveBarsPerSecond).rounded())
                        let startIdx = max(0, centerBar - halfBars)
                        let endIdx = max(startIdx, centerBar + halfBars)
                        let totalBars = controller.liveLevelsCount()
                        let slice: [Float] = totalBars > 0 && startIdx < totalBars
                            ? controller.liveLevelsSlice(range: startIdx...min(totalBars - 1, endIdx))
                            : []
                        ZoomedWaveformView(
                            levels: slice,
                            sliceStartIndex: startIdx,
                            maxAmplitude: 1.0,
                            duration: elapsed,
                            currentTime: displayTime,
                            isLive: true,
                            isPaused: true,
                            fixedBarsPerSecond: controller.liveBarsPerSecond,
                            onSeek: { sec in
                                controller.scrubPausedRecording(to: sec)
                            },
                            onSeekDelta: { dt in
                                controller.scrubPausedRecording(by: dt)
                            }
                        )
                    } else {
                        TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: false)) { _ in
                            let elapsed = controller.liveRecordingElapsed()
                            let centerBar = Int((elapsed * controller.liveBarsPerSecond).rounded())
                            let halfBars = Int((6.0 * controller.liveBarsPerSecond).rounded())
                            let startIdx = max(0, centerBar - halfBars)
                            let endIdx = max(startIdx, centerBar + halfBars)
                            let totalBars = controller.liveLevelsCount()
                            let slice: [Float] = totalBars > 0 && startIdx < totalBars
                                ? controller.liveLevelsSlice(range: startIdx...min(totalBars - 1, endIdx))
                                : []
                            ZoomedWaveformView(
                                levels: slice,
                                sliceStartIndex: startIdx,
                                maxAmplitude: 1.0,
                                duration: elapsed,
                                currentTime: elapsed,
                                isLive: true,
                                isPaused: false,
                                fixedBarsPerSecond: controller.liveBarsPerSecond
                            )
                        }
                    }
                } else if let rec = controller.selectedRecording {
                    let _ = controller.playbackSeekTick
                    if controller.isPlaying {
                        TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: false)) { _ in
                            ZoomedWaveformView(
                                levels: rec.waveform.isEmpty ? Array(repeating: 0.04, count: 120) : rec.waveform,
                                sliceStartIndex: 0,
                                maxAmplitude: controller.selectedWaveformPeak,
                                duration: max(0.01, controller.playbackDuration),
                                currentTime: controller.currentPlaybackTime(),
                                isLive: false,
                                isPaused: false,
                                onSeek: { sec in controller.seek(to: sec) },
                                onSeekDelta: { dt in controller.skip(by: dt) }
                            )
                        }
                    } else {
                        ZoomedWaveformView(
                            levels: rec.waveform.isEmpty ? Array(repeating: 0.04, count: 120) : rec.waveform,
                            sliceStartIndex: 0,
                            maxAmplitude: controller.selectedWaveformPeak,
                            duration: max(0.01, controller.playbackDuration),
                            currentTime: controller.currentPlaybackTime(),
                            isLive: false,
                            isPaused: false,
                            onSeek: { sec in controller.seek(to: sec) },
                            onSeekDelta: { dt in controller.skip(by: dt) }
                        )
                    }
                } else {
                    ZStack {
                        Color(nsColor: .init(calibratedWhite: 0.20, alpha: 1.0))
                        Image(systemName: "waveform")
                            .font(.system(size: 40, weight: .ultraLight))
                            .foregroundStyle(.white.opacity(0.28))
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
            .frame(minHeight: 150, maxHeight: .infinity)

            VStack(spacing: 12) {
                if controller.isRecording {
                    Group {
                        if controller.isRecordingPaused {
                            let elapsed = controller.liveRecordingElapsed()
                            let displayTime = max(0, min(elapsed, controller.pausedScrubTime ?? elapsed))
                            OverviewMinimapView(
                                levels: controller.liveMinimapLevels(targetCount: 320),
                                maxAmplitude: 1.0,
                                duration: elapsed,
                                currentTime: displayTime,
                                isLive: true,
                                isPaused: true,
                                onSeek: { sec in
                                    controller.scrubPausedRecording(to: sec)
                                }
                            )
                        } else {
                            TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: false)) { _ in
                                let elapsed = controller.liveRecordingElapsed()
                                OverviewMinimapView(
                                    levels: controller.liveMinimapLevels(targetCount: 320),
                                    maxAmplitude: 1.0,
                                    duration: elapsed,
                                    currentTime: elapsed,
                                    isLive: true,
                                    isPaused: false
                                )
                            }
                        }
                    }
                    .padding(.horizontal, 26)
                    .padding(.top, 14)
                } else if let rec = controller.selectedRecording {
                    let _ = controller.playbackSeekTick
                    Group {
                        if controller.isPlaying {
                            TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: false)) { _ in
                                OverviewMinimapView(
                                    levels: rec.waveform.isEmpty ? Array(repeating: 0.04, count: 120) : rec.waveform,
                                    maxAmplitude: controller.selectedWaveformPeak,
                                    duration: max(0.01, controller.playbackDuration),
                                    currentTime: controller.currentPlaybackTime(),
                                    isLive: false,
                                    onSeek: { sec in controller.seek(to: sec) }
                                )
                            }
                        } else {
                            OverviewMinimapView(
                                levels: rec.waveform.isEmpty ? Array(repeating: 0.04, count: 120) : rec.waveform,
                                maxAmplitude: controller.selectedWaveformPeak,
                                duration: max(0.01, controller.playbackDuration),
                                currentTime: controller.currentPlaybackTime(),
                                isLive: false,
                                onSeek: { sec in controller.seek(to: sec) }
                            )
                        }
                    }
                    .padding(.horizontal, 26)
                    .padding(.top, 12)
                } else {
                    Spacer().frame(height: 8)
                }

                if !controller.isRecording,
                   let rec = controller.selectedRecording,
                   let stats = rec.echoStats,
                   stats.wasApplied {
                    HStack(spacing: 6) {
                        Image(systemName: "waveform.badge.minus")
                            .foregroundStyle(.green)
                        Text(String(format: "Echo -%.1f dB · %.0f ms", stats.totalERLEdB, stats.alignment.delayMs))
                    }
                    .font(.caption2.weight(.medium).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 2)
                    .background(Color.green.opacity(0.12), in: Capsule())
                }

                if controller.isRecording {
                    if controller.isRecordingPaused {
                        let t = controller.pausedScrubTime ?? controller.liveRecordingElapsed()
                        Text(RecordingItem.formatTimecodeHundredths(t))
                            .font(.system(size: 29, weight: .semibold, design: .rounded).monospacedDigit())
                            .foregroundStyle(.white)
                    } else {
                        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: false)) { _ in
                            Text(RecordingItem.formatTimecodeHundredths(controller.liveRecordingElapsed()))
                                .font(.system(size: 29, weight: .semibold, design: .rounded).monospacedDigit())
                                .foregroundStyle(.white)
                        }
                    }
                } else {
                    let _ = controller.playbackSeekTick
                    if controller.isPlaying {
                        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: false)) { _ in
                            Text(RecordingItem.formatTimecodeHundredths(controller.currentPlaybackTime()))
                                .font(.system(size: 29, weight: .semibold, design: .rounded).monospacedDigit())
                                .foregroundStyle(.white)
                        }
                    } else {
                        Text(RecordingItem.formatTimecodeHundredths(controller.currentPlaybackTime()))
                            .font(.system(size: 29, weight: .semibold, design: .rounded).monospacedDigit())
                            .foregroundStyle(.white)
                    }
                }

                if controller.isRecording {
                    HStack {
                        Button {
                            controller.togglePauseRecording()
                        } label: {
                            ZStack {
                                Capsule()
                                    .fill(Color.white.opacity(0.001))
                                Capsule()
                                    .strokeBorder(Color.white.opacity(0.75), lineWidth: 1.5)
                                Image(systemName: controller.isRecordingPaused ? "play.fill" : "pause.fill")
                                    .font(.system(size: 16, weight: .bold))
                                    .foregroundStyle(Color(red: 1.0, green: 0.32, blue: 0.27))
                            }
                            .frame(width: 96, height: 36)
                            .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)

                        Spacer()

                        HStack(spacing: 28) {
                            Image(systemName: "gobackward.15")
                                .font(.system(size: 18, weight: .medium))
                                .foregroundStyle(.white.opacity(0.28))
                            Image(systemName: "play.fill")
                                .font(.system(size: 22, weight: .bold))
                                .foregroundStyle(.white.opacity(0.28))
                            Image(systemName: "goforward.15")
                                .font(.system(size: 18, weight: .medium))
                                .foregroundStyle(.white.opacity(0.28))
                        }

                        Spacer()

                        Button {
                            controller.stopRecording()
                        } label: {
                            Text("Done")
                                .font(.system(size: 13.5, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(width: 96, height: 36)
                                .background(Color(nsColor: .init(calibratedWhite: 0.24, alpha: 1.0)), in: Capsule())
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 40)
                    .padding(.top, 4)
                    .padding(.bottom, 10)
                } else {
                    HStack(spacing: 32) {
                        Button {
                            controller.skip(by: -15)
                        } label: {
                            Image(systemName: "gobackward.15")
                                .font(.system(size: 19, weight: .medium))
                                .foregroundStyle(.white.opacity(0.88))
                        }
                        .buttonStyle(.plain)
                        .disabled(controller.selectedRecording == nil || controller.isProcessing)

                        Button {
                            controller.togglePlayback()
                        } label: {
                            Image(systemName: controller.isPlaying ? "pause.fill" : "play.fill")
                                .font(.system(size: 24, weight: .bold))
                                .foregroundStyle(.white)
                                .frame(width: 38, height: 30)
                        }
                        .buttonStyle(.plain)
                        .disabled(controller.selectedRecording == nil || controller.isProcessing)
                        .keyboardShortcut(.space, modifiers: [])

                        Button {
                            controller.skip(by: 15)
                        } label: {
                            Image(systemName: "goforward.15")
                                .font(.system(size: 19, weight: .medium))
                                .foregroundStyle(.white.opacity(0.88))
                        }
                        .buttonStyle(.plain)
                        .disabled(controller.selectedRecording == nil || controller.isProcessing)
                    }

                    if let rec = controller.selectedRecording, rec.backingTrackID != nil {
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
            }
            .padding(.bottom, controller.isRecording ? 14 : (showTools ? 12 : 18))

            if showTools && !controller.isRecording {
                Divider().opacity(0.45)
                ControlsBarView(controller: controller, isCompact: isCompact)
                    .frame(height: isCompact ? 228 : 126)
                    .background(Color(nsColor: .init(calibratedWhite: 0.135, alpha: 1.0)))
                    .transition(.opacity)
            }
            }
        }
        .background(Color(nsColor: .init(calibratedWhite: 0.115, alpha: 1.0)))
    }
}
