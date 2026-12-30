import SwiftUI

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        Stager.shared.systemCompletion = completionHandler
        Stager.shared.reconnect()
    }
}

@main
struct PS4TransferApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var engine = Engine()

    var body: some Scene {
        WindowGroup {
            TabView {
                TransferView().tabItem { Label("Transfer", systemImage: "arrow.up.circle") }
                SettingsView().tabItem { Label("PS4", systemImage: "gamecontroller") }
                LogView().tabItem { Label("Log", systemImage: "list.bullet.rectangle") }
            }
            .environmentObject(engine)
            .preferredColorScheme(.dark)
            .tint(Color(red: 1, green: 0.2, blue: 0.33))
        }
    }
}
