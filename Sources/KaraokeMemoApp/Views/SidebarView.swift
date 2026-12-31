import SwiftUI
import UniformTypeIdentifiers

struct SidebarView: View {
    @ObservedObject var controller: AudioStudioController
    @State private var searchText = ""
    @State private var isDropTargeted = false
    @State private var editingID: UUID?
    @State private var draftTitle = ""

    private var filteredRecordings: [RecordingItem] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return controller.recordings }
        return controller.recordings.filter {
            $0.title.localizedCaseInsensitiveContains(q) ||
            ($0.backingTrackTitle?.localizedCaseInsensitiveContains(q) ?? false)
        }
    }

    var body: some View {
        VStack(spacing: 0) {

            Text("All Recordings")
                .font(.headline.weight(.semibold))
                .frame(maxWidth: .infinity)
                .padding(.top, 10)
                .padding(.bottom, 8)

            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField("Titles, Backing Tracks", text: $searchText)
                    .textFieldStyle(.plain)
                    .font(.callout)
                if !searchText.isEmpty {
                    Button {
                        searchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
            .padding(.horizontal, 12)
            .padding(.bottom, 10)

            Divider().opacity(0.45)

            ScrollView {
                LazyVStack(spacing: 0) {
                    if filteredRecordings.isEmpty {
                        VStack(spacing: 6) {
                            Image(systemName: "waveform")
                                .font(.title2)
                                .foregroundStyle(.tertiary)
                            Text(controller.recordings.isEmpty ? "No recordings yet" : "No matches")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 36)
                    } else {
                        ForEach(filteredRecordings) { item in
                            let isSelected = (controller.selectedRecordingID == item.id)
                            recordingRow(item, isSelected: isSelected)
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    controller.selectRecording(item)
                                }
                                .contextMenu {
                                    Button("Rename") {
                                        editingID = item.id
                                        draftTitle = item.title
                                    }
                                    Button("Reveal in Finder") {
                                        controller.revealInFinder(item)
                                    }
                                    if item.backingTrackID != nil {
                                        Button("Re-run Echo Cancellation") {
                                            controller.selectRecording(item)
                                            controller.reprocessSelectedRecording()
                                        }
                                    }
                                    Divider()
                                    Button("Delete", role: .destructive) {
                                        controller.deleteRecording(item)
                                    }
                                }

                            if !isSelected {
                                Divider()
                                    .opacity(0.35)
                                    .padding(.leading, 14)
                            }
                        }
                    }
                }
            }

            Divider().opacity(0.45)

            VStack(spacing: 0) {
                backingTrackCompactBar
                    .padding(.horizontal, 12)
                    .frame(maxHeight: .infinity)
                    .background(isDropTargeted ? Color.accentColor.opacity(0.18) : Color.clear)
                    .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
                        handleDrop(providers: providers)
                    }

                Divider().opacity(0.35)

                bottomRecordDock
                    .frame(maxWidth: .infinity)
                    .frame(height: 66)
                    .background(Color(nsColor: .init(calibratedWhite: 0.14, alpha: 1.0)))
            }
            .frame(height: 126)
        }
        .background(Color(nsColor: .init(calibratedWhite: 0.115, alpha: 1.0)))
        .navigationSplitViewColumnWidth(min: 225, ideal: 268, max: 320)
    }

    @ViewBuilder
    private func recordingRow(_ item: RecordingItem, isSelected: Bool) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            if editingID == item.id {
                TextField("Title", text: $draftTitle, onCommit: {
                    controller.renameRecording(item, newTitle: draftTitle)
                    editingID = nil
                })
                .textFieldStyle(.roundedBorder)
                .onExitCommand { editingID = nil }
            } else {
                Text(item.title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(isSelected ? .white : .primary)
                    .lineLimit(1)
            }

            HStack(spacing: 6) {
                Text(item.formattedDate)
                    .font(.system(size: 11.5))
                    .foregroundStyle(isSelected ? Color.white.opacity(0.85) : .secondary)
                    .lineLimit(1)

                if let stats = item.echoStats, stats.wasApplied {
                    Image(systemName: "waveform.badge.minus")
                        .font(.system(size: 10))
                        .foregroundStyle(isSelected ? Color.white.opacity(0.9) : .green)
                        .help(String(format: "Echo cancelled %.1f dB", stats.totalERLEdB))
                } else if item.backingTrackTitle != nil {
                    Image(systemName: "music.note")
                        .font(.system(size: 10))
                        .foregroundStyle(isSelected ? Color.white.opacity(0.85) : .secondary)
                }

                Spacer()

                Text(item.formattedDuration)
                    .font(.system(size: 11.5).monospacedDigit())
                    .foregroundStyle(isSelected ? Color.white.opacity(0.9) : .secondary)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(isSelected ? Color(red: 0.21, green: 0.50, blue: 0.98) : Color.clear)
    }

    private var backingTrackCompactBar: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "music.note")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text("Backing Track")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    openImportPanel()
                } label: {
                    Label("Import", systemImage: "plus")
                        .font(.caption2.weight(.semibold))
                }
                .buttonStyle(.borderless)
                .help("Import karaoke MP3, M4A, WAV, AAC, or FLAC")
            }

            if controller.backingTracks.isEmpty {
                Button {
                    openImportPanel()
                } label: {
                    Text("Drop karaoke MP3 here or click to import")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .background(
                            RoundedRectangle(cornerRadius: 7)
                                .strokeBorder(
                                    isDropTargeted ? Color.accentColor : Color.white.opacity(0.18),
                                    style: StrokeStyle(lineWidth: 1, dash: [4, 3])
                                )
                        )
                }
                .buttonStyle(.plain)
            } else {
                HStack(spacing: 6) {
                    if let active = controller.activeBackingTrack {
                        Button {
                            controller.togglePreviewBacking(active)
                        } label: {
                            Image(systemName: controller.isPreviewingBacking ? "stop.circle.fill" : "play.circle.fill")
                                .font(.callout)
                        }
                        .buttonStyle(.borderless)
                        .help("Preview track")
                    }

                    Picker("", selection: $controller.activeBackingTrackID) {
                        Text("None (Voice Memo)").tag(UUID?.none)
                        ForEach(controller.backingTracks) { track in
                            Text(track.title).tag(UUID?.some(track.id))
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .controlSize(.small)

                    if let active = controller.activeBackingTrack {
                        Menu {
                            if let rec = controller.selectedRecording, rec.backingTrackID != active.id {
                                Button("Match & Cancel from Selected Take") {
                                    controller.matchBackingTrackToSelectedRecording(active)
                                }
                            }
                            Button("Import Another Track...") { openImportPanel() }
                            Divider()
                            Button("Remove Track", role: .destructive) {
                                controller.deleteBackingTrack(active)
                            }
                        } label: {
                            Image(systemName: "ellipsis.circle")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .menuStyle(.borderlessButton)
                        .frame(width: 20)
                    }
                }
            }
        }
    }

    private var bottomRecordDock: some View {
        HStack(spacing: 18) {
            if controller.isRecording {
                Button {
                    controller.togglePauseRecording()
                } label: {
                    Image(systemName: controller.isRecordingPaused ? "play.circle.fill" : "pause.circle.fill")
                        .font(.system(size: 28))
                        .foregroundStyle(.white.opacity(0.8))
                }
                .buttonStyle(.plain)
                .help(controller.isRecordingPaused ? "Resume recording" : "Pause recording")

                Button {
                    controller.stopRecording()
                } label: {
                    ZStack {
                        Circle()
                            .stroke(Color.white.opacity(0.75), lineWidth: 2.5)
                            .frame(width: 48, height: 48)
                        RoundedRectangle(cornerRadius: 5)
                            .fill(Color(red: 1.0, green: 0.29, blue: 0.25))
                            .frame(width: 19, height: 19)
                    }
                }
                .buttonStyle(.plain)
                .help("Stop recording (⌘R)")
            } else {
                Button {
                    controller.startRecording()
                } label: {
                    ZStack {
                        Circle()
                            .stroke(Color.white.opacity(0.82), lineWidth: 2.5)
                            .frame(width: 48, height: 48)
                        Circle()
                            .fill(Color(red: 0.96, green: 0.30, blue: 0.26))
                            .frame(width: 38, height: 38)
                    }
                }
                .buttonStyle(.plain)
                .disabled(controller.isProcessing)
                .help("Record new take (⌘R)")
            }
        }
    }

    private func openImportPanel() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.mp3, .mpeg4Audio, .wav, .aiff, .audio]
        panel.prompt = "Import"
        if panel.runModal() == .OK, let url = panel.url {
            controller.importBackingTrack(url: url)
        }
    }

    private func handleDrop(providers: [NSItemProvider]) -> Bool {
        guard let provider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }) else {
            return false
        }
        provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
            guard let data = item as? Data,
                  let url = URL(dataRepresentation: data, relativeTo: nil) else { return }
            Task { @MainActor in
                controller.importBackingTrack(url: url)
            }
        }
        return true
    }
}
