import AppKit
import SwiftUI

@main
struct KaraokeMemoApp: App {
    init() {
        NSApplication.shared.setActivationPolicy(.regular)
        NSApplication.shared.activate(ignoringOtherApps: true)
    }

    var body: some Scene {
        WindowGroup("Your Karaoke") {
            ContentView()
        }
        .defaultSize(width: 1200, height: 540)
        .windowStyle(.titleBar)
    }
}
