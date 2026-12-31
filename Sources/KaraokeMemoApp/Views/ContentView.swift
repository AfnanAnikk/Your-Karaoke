import SwiftUI

struct ContentView: View {
    @StateObject private var controller = AudioStudioController()
    @State private var showTools = true
    @State private var showRenameAlert = false
    @State private var draftTitle = ""

    private var windowTitle: String {
        if controller.isRecording {
            return "Recording..."
        }
        return controller.selectedRecording?.title ?? "Your Karaoke"
    }

    var body: some View {
        NavigationSplitView {
            SidebarView(controller: controller)
        } detail: {
            RecordingStageView(controller: controller, showTools: $showTools)
                .navigationTitle(windowTitle)
        }
        .preferredColorScheme(.dark)
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {

                Menu {
                    Button("Export Karaoke Mix (.m4a)") {
                        controller.exportSelected(includeBacking: true, asM4A: true)
                    }
                    Button("Export Karaoke Mix (.wav)") {
                        controller.exportSelected(includeBacking: true, asM4A: false)
                    }
                    Divider()
                    Button("Export Clean Vocal (.m4a)") {
                        controller.exportSelected(includeBacking: false, asM4A: true)
                    }
                    Button("Export Clean Vocal (.wav)") {
                        controller.exportSelected(includeBacking: false, asM4A: false)
                    }
                } label: {
                    Image(systemName: "square.and.arrow.up")
                }
                .disabled(controller.selectedRecording == nil || controller.isProcessing)
                .help("Export mix or clean vocal")

                Button {
                    if let rec = controller.selectedRecording {
                        controller.deleteRecording(rec)
                    }
                } label: {
                    Image(systemName: "trash")
                }
                .disabled(controller.selectedRecording == nil || controller.isRecording)
                .help("Delete selected recording")

                Button {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        showTools.toggle()
                    }
                } label: {
                    Image(systemName: "slider.horizontal.3")
                        .foregroundStyle(showTools ? Color.accentColor : .primary)
                }
                .help("Show or hide Karaoke Reverb, Noise Gate & Echo Cancel controls")

                Menu {
                    if !controller.availableInputs.isEmpty {
                        Section("Microphone") {
                            ForEach(controller.availableInputs) { dev in
                                Button {
                                    controller.selectedInputID = dev.id
                                } label: {
                                    HStack {
                                        Text(dev.name)
                                        if controller.selectedInputID == dev.id {
                                            Image(systemName: "checkmark")
                                        }
                                    }
                                }
                            }
                        }
                    }
                    Divider()
                    Toggle("Live Headphone Monitor", isOn: Binding(
                        get: { controller.settings.liveMonitorEnabled },
                        set: {
                            controller.settings.liveMonitorEnabled = $0
                            controller.applySettingsChange()
                        }
                    ))
                    Toggle("Play Backing Track on Record", isOn: Binding(
                        get: { controller.settings.playBackingTrackWhileRecording },
                        set: {
                            controller.settings.playBackingTrackWhileRecording = $0
                            controller.applySettingsChange()
                        }
                    ))
                    if controller.selectedRecording != nil {
                        Divider()
                        Button("Rename Take...") {
                            draftTitle = controller.selectedRecording?.title ?? ""
                            showRenameAlert = true
                        }
                    }
                } label: {
                    Image(systemName: "mic")
                }
                .help("Microphone & monitoring options")
            }
        }
        .alert("Rename Recording", isPresented: $showRenameAlert) {
            TextField("Title", text: $draftTitle)
            Button("Cancel", role: .cancel) {}
            Button("Save") {
                if let rec = controller.selectedRecording {
                    controller.renameRecording(rec, newTitle: draftTitle)
                }
            }
        }
        .alert("Your Karaoke", isPresented: Binding(
            get: { controller.errorMessage != nil },
            set: { if !$0 { controller.errorMessage = nil } }
        )) {
            Button("OK") { controller.errorMessage = nil }
        } message: {
            Text(controller.errorMessage ?? "")
        }
        .background(
            Button("") {
                controller.toggleRecording()
            }
            .keyboardShortcut("r", modifiers: .command)
            .opacity(0)
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
        )
        .frame(minWidth: 740, minHeight: 480)
    }
}
