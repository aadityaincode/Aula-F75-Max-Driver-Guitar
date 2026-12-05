import SwiftUI

@main
struct AulaF75MaxDriverApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var model = AppViewModel()
    @StateObject private var profiles = LightingProfileStore()

    var body: some Scene {
        WindowGroup(id: "main") {
            ContentView()
                .safeAreaInset(edge: .top, spacing: 0) { UpdateBanner() }
                .task { UpdateStore.shared.checkIfDue() }
                .onChange(of: scenePhase) { _, phase in if phase == .active { UpdateStore.shared.checkIfDue() } }
                .environmentObject(model)
                .environmentObject(model.guitar)
                .environmentObject(profiles)
        }
        // The title bar is hidden so the sidebar runs under the window
        // buttons; each page draws its own large title instead.
        .commands {
            CommandGroup(after: .appInfo) {
                Button(L10n.text("Check for Updates…")) { UpdateStore.shared.check() }
            }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1040, height: 700)
        .windowResizability(.contentMinSize)

        // A guitar in the menu bar while Guitar Mode is on.
        MenuBarExtra(isInserted: Binding(get: { model.guitarModeOn }, set: { _ in })) {
            GuitarMenuBarMenu()
                .environmentObject(model.guitar)
        } label: {
            Image(systemName: "guitars.fill")
                .accessibilityLabel(L10n.text("Guitar Mode is on"))
        }
    }
}

/// The menu under the menu bar guitar.
private struct GuitarMenuBarMenu: View {
    @EnvironmentObject private var guitar: GuitarController
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Text(L10n.text("Guitar Mode is on"))
        Button(L10n.text("Turn Off Guitar Mode")) {
            guitar.stopLights(reason: nil)
        }
        Divider()
        Button(L10n.text("Open Aula F75 Max Driver")) {
            // Bring the existing window forward; open one only if it was closed.
            if let window = NSApp.windows.first(where: { $0.identifier?.rawValue.hasPrefix("main") == true }) {
                window.makeKeyAndOrderFront(nil)
            } else {
                openWindow(id: "main")
            }
            NSApp.activate()
        }
    }
}
