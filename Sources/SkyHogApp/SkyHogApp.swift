import SkyHogCore
import SwiftUI

@main
struct SkyHogApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    private let appState = AppState.shared

    var body: some Scene {
        SkyHogRootScene(appState: appState)
    }
}
