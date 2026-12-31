import KaraokeDSP
import SwiftUI

struct ControlsBarView: View {
    @ObservedObject var controller: AudioStudioController

    private let gateMinDB: Double = -60.0
    private let gateMaxDB: Double = -22.0

    private var gateStrengthPercent: Double {
        let db = Double(controller.settings.noiseControl.gateThresholdDB)
        return max(0, min(100, (db - gateMinDB) / (gateMaxDB - gateMinDB) * 100.0))
    }

    private func setGateStrengthPercent(_ percent: Double) {
        let clamped = max(0, min(100, percent))
        let db = gateMinDB + (clamped / 100.0) * (gateMaxDB - gateMinDB)
        controller.settings.noiseControl.gateThresholdDB = Float(db)
        controller.applySettingsChange()
    }

    private let gridColumns = [
        GridItem(.adaptive(minimum: 195, maximum: 520), spacing: 12)
    ]

    var body: some View {
        LazyVGrid(columns: gridColumns, alignment: .leading, spacing: 12) {

            toolCard {
                HStack(spacing: 8) {
                    Label("Reverb", systemImage: "sparkles")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                    Spacer()
                    Picker("", selection: Binding(
                        get: { controller.settings.vocalFX.reverbPreset },
                        set: { preset in
                            controller.settings.vocalFX.reverbPreset = preset
                            controller.settings.vocalFX.reverbMix = preset.defaultWetMix
                            controller.applySettingsChange()
                        }
                    )) {
                        ForEach(KaraokeReverbPreset.allCases) { preset in
                            Text(preset.rawValue).tag(preset)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .controlSize(.small)
                    .frame(maxWidth: 122)
                }

                HStack(spacing: 8) {
                    Slider(
                        value: Binding(
                            get: { Double(controller.settings.vocalFX.reverbMix) },
                            set: {
                                controller.settings.vocalFX.reverbMix = Float($0)
                                if $0 > 0.5 && controller.settings.vocalFX.reverbPreset == .off {
                                    controller.settings.vocalFX.reverbPreset = .karaokeHall
                                }
                                controller.applySettingsChange()
                            }
                        ),
                        in: 0...65
                    )
                    Text("\(Int(controller.settings.vocalFX.reverbMix))%")
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 40, alignment: .trailing)
                }

                Text(controller.settings.vocalFX.reverbPreset.shortDescription)
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }

            toolCard {
                HStack(spacing: 8) {
                    Toggle(isOn: Binding(
                        get: { controller.settings.noiseControl.gateEnabled },
                        set: {
                            controller.settings.noiseControl.gateEnabled = $0
                            controller.applySettingsChange()
                        }
                    )) {
                        Label("Noise Gate", systemImage: "wave.3.right")
                            .font(.subheadline.weight(.semibold))
                    }
                    .toggleStyle(.checkbox)

                    Spacer()

                    Toggle("Denoise", isOn: Binding(
                        get: { controller.settings.noiseControl.denoiseEnabled },
                        set: {
                            controller.settings.noiseControl.denoiseEnabled = $0
                            controller.applySettingsChange()
                        }
                    ))
                    .toggleStyle(.checkbox)
                    .controlSize(.small)
                    .font(.caption)
                }

                HStack(spacing: 8) {
                    Slider(
                        value: Binding(
                            get: { gateStrengthPercent },
                            set: { setGateStrengthPercent($0) }
                        ),
                        in: 0...100
                    )
                    .disabled(!controller.settings.noiseControl.gateEnabled)
                    Text("\(Int(gateStrengthPercent.rounded()))%")
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 40, alignment: .trailing)
                }

                HStack {
                    Text("Right = stronger gate")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                    Spacer()
                    Text(String(format: "Threshold %.0f dB", controller.settings.noiseControl.gateThresholdDB))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
            }

            toolCard {
                HStack(spacing: 8) {
                    Toggle(isOn: Binding(
                        get: { controller.settings.echoCancel.enabled },
                        set: {
                            controller.settings.echoCancel.enabled = $0
                            controller.applySettingsChange()
                        }
                    )) {
                        Label("Echo Cancel", systemImage: "waveform.badge.minus")
                            .font(.subheadline.weight(.semibold))
                    }
                    .toggleStyle(.checkbox)

                    Spacer()

                    if controller.selectedRecording != nil && !controller.isRecording {
                        Button("Re-apply") {
                            controller.reprocessSelectedRecording()
                        }
                        .controlSize(.small)
                        .buttonStyle(.bordered)
                        .disabled(controller.isProcessing)
                        .help("Re-run echo cancellation, denoise & noise gate on the selected take")
                    }
                }

                HStack(spacing: 8) {
                    Slider(
                        value: Binding(
                            get: { Double(controller.settings.echoCancel.residualSuppressionStrength) },
                            set: {
                                controller.settings.echoCancel.residualSuppressionStrength = Float($0)
                                controller.applySettingsChange()
                            }
                        ),
                        in: 0...1
                    )
                    .disabled(!controller.settings.echoCancel.enabled)
                    Text("\(Int((controller.settings.echoCancel.residualSuppressionStrength * 100).rounded()))%")
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 40, alignment: .trailing)
                }

                Text("Removes backing track bleed & echo")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }

            toolCard {
                HStack(spacing: 8) {
                    Toggle(isOn: Binding(
                        get: { controller.settings.vocalFX.vocalPolishEnabled },
                        set: {
                            controller.settings.vocalFX.vocalPolishEnabled = $0
                            controller.applySettingsChange()
                        }
                    )) {
                        Label("Vocal Polish & Mix", systemImage: "slider.horizontal.3")
                            .font(.subheadline.weight(.semibold))
                    }
                    .toggleStyle(.checkbox)
                    Spacer()
                }

                HStack(spacing: 8) {
                    Label("Voice", systemImage: "mic.fill")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(width: 54, alignment: .leading)
                    Slider(
                        value: Binding(
                            get: { Double(controller.settings.vocalFX.vocalGain) },
                            set: {
                                controller.settings.vocalFX.vocalGain = Float($0)
                                controller.applySettingsChange()
                            }
                        ),
                        in: 0...1.8
                    )
                    .controlSize(.small)
                    Text("\(Int((controller.settings.vocalFX.vocalGain * 100).rounded()))%")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 38, alignment: .trailing)
                }

                HStack(spacing: 8) {
                    Label("Music", systemImage: "music.note")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(width: 54, alignment: .leading)
                    Slider(
                        value: Binding(
                            get: { Double(controller.settings.vocalFX.backingGain) },
                            set: {
                                controller.settings.vocalFX.backingGain = Float($0)
                                controller.applySettingsChange()
                            }
                        ),
                        in: 0...1.3
                    )
                    .controlSize(.small)
                    Text("\(Int((controller.settings.vocalFX.backingGain * 100).rounded()))%")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 38, alignment: .trailing)
                }
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
    }

    @ViewBuilder
    private func toolCard<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            content()
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 11)
        .frame(maxWidth: .infinity, minHeight: 100, alignment: .topLeading)
        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 13))
        .overlay(
            RoundedRectangle(cornerRadius: 13)
                .strokeBorder(Color.primary.opacity(0.06), lineWidth: 1)
        )
    }
}
