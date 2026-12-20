import SwiftUI

@main
struct TurmitesApp: App {
    @State private var appState = AppState()

    var body: some Scene {
        WindowGroup(id: "main") {
            ContentView()
                .environment(appState)
                // Wide enough that the §6.3 transport bar always fits.
                .frame(minWidth: 1_200, minHeight: 640)
        }
        // The custom TopBar (ContentView) owns the top strip; the system
        // titlebar is hidden outright so no window-appearance-coloured
        // title text can ever be drawn over it (sessions 8-9).
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1_300, height: 860)
        .commands {
            TurmitesCommands(appState: appState)
        }

        Settings {
            SettingsView()
        }

        // The Help window (M8): an auxiliary scene like Settings — the Lab
        // itself stays a single window. Try-it buttons in Help drive the
        // main window's Lab through the shared AppState.
        Window("Turmites Help", id: "help") {
            HelpView()
                .environment(appState)
        }
        .defaultSize(width: 820, height: 620)
    }
}
