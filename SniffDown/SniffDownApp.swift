import SwiftUI

@main
struct SniffDownApp: App {
    @StateObject private var store = TaskStore.shared

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(store)
                .preferredColorScheme(colorScheme)
                .onOpenURL { url in
                    store.handleIncoming(url)
                }
        }
    }

    private var colorScheme: ColorScheme? {
        switch store.settings.theme {
        case 1: return .light
        case 2: return .dark
        default: return nil
        }
    }
}
