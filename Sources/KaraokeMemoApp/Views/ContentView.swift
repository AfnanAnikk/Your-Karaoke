import SwiftUI

struct ContentView: View {
    @StateObject private var controller = AudioStudioController()
    @State private var showTools = true
    @State private var showSidebar = true
    @State private var showRenameAlert = false
    @State private var draftTitle = ""

    private var windowTitle: String {
        if controller.isRecording {
            return controller.activeRecordingTitle
        }
        return controller.selectedRecording?.title ?? "Your Karaoke"
    }

    private var sidebarVisible: Bool {
        showSidebar && !controller.isRecording
    }

    var body: some View {
        HStack(spacing: 0) {
            ZStack(alignment: .trailing) {
                SidebarView(controller: controller)
                    .frame(width: 260)
                    .opacity(sidebarVisible ? 1 : 0)
            }
            .frame(width: sidebarVisible ? 260 : 0, alignment: .trailing)
            .clipped()

            if sidebarVisible {
                Rectangle()
                    .fill(Color.black.opacity(0.45))
                    .frame(width: 1)
            }

            RecordingStageView(controller: controller, showTools: $showTools)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .navigationTitle(windowTitle)
        .preferredColorScheme(.dark)
        .animation(.easeOut(duration: 0.22), value: controller.isRecording)
        .animation(.easeOut(duration: 0.20), value: showSidebar)
        .toolbar {
            ToolbarItem(placement: .navigation) {
                if !controller.isRecording {
                    Button {
                        showSidebar.toggle()
                    } label: {
                        Image(systemName: "sidebar.leading")
                    }
                }
            }

            ToolbarItemGroup(placement: .primaryAction) {
                if !controller.isRecording {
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

                    Button {
                        if let rec = controller.selectedRecording {
                            controller.deleteRecording(rec)
                        }
                    } label: {
                        Image(systemName: "trash")
                    }
                    .disabled(controller.selectedRecording == nil)
                }

                Button {
                    withAnimation(.easeOut(duration: 0.18)) {
                        showTools.toggle()
                    }
                } label: {
                    Image(systemName: "slider.horizontal.3")
                        .foregroundStyle(showTools && !controller.isRecording ? Color.accentColor : .primary)
                }
                .disabled(controller.isRecording)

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
                    if controller.selectedRecording != nil && !controller.isRecording {
                        Divider()
                        Button("Rename Take...") {
                            draftTitle = controller.selectedRecording?.title ?? ""
                            showRenameAlert = true
                        }
                    }
                } label: {
                    Image(systemName: "mic")
                }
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
