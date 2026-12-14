import SwiftUI
import CloudKit
import UserNotifications
import KnifeKit

@main
struct KnifeiOSApp: App {
    @UIApplicationDelegateAdaptor(PushDelegate.self) var pushDelegate
    @StateObject private var store = MirrorStore.shared

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(store)
                .preferredColorScheme(nil)
        }
    }
}

final class PushDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        if !DemoData.enabled {
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
            application.registerForRemoteNotifications()
        }
        return true
    }

    // Share invitations (collaborative mode) arrive through the window scene, so the app needs
    // a scene delegate even though SwiftUI runs the scene.
    func application(_ application: UIApplication, configurationForConnecting session: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let cfg = UISceneConfiguration(name: nil, sessionRole: session.role)
        cfg.delegateClass = ShareSceneDelegate.self
        return cfg
    }

    func application(_ application: UIApplication,
                     didReceiveRemoteNotification userInfo: [AnyHashable: Any],
                     fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void) {
        Task { @MainActor in
            await MirrorStore.shared.refresh()
            completionHandler(.newData)
        }
    }

    // tapping a push opens its session
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        let n = CKNotification(fromRemoteNotificationDictionary: response.notification.request.content.userInfo) as? CKQueryNotification
        if let id = (n?.recordID?.recordName.split(separator: "-").last).flatMap({ Int($0) }), id > 63 { // "alert-<tab id>"; 0…63 has no tab
            Task { @MainActor in MirrorStore.shared.openRequest = "tab-\(id)" }
        }
        completionHandler()
    }

    // show pushes while the app is foregrounded too
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }
}

final class ShareSceneDelegate: NSObject, UIWindowSceneDelegate {
    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
        if let m = options.cloudKitShareMetadata { MirrorStore.shared.accept(m) } // cold launch from the link
    }
    func windowScene(_ windowScene: UIWindowScene, userDidAcceptCloudKitShareWith metadata: CKShare.Metadata) {
        MirrorStore.shared.accept(metadata)
    }
}

struct RootView: View {
    @EnvironmentObject var store: MirrorStore
    @Environment(\.scenePhase) private var phase

    var body: some View {
        Group {
            if store.iCloudAvailable || !store.tabs.isEmpty {
                SessionListView()
            } else {
                VStack(spacing: 16) {
                    Text("Knife Terminal").font(.custom("Space Mono Bold", size: 13))
                    Text("Sign into iCloud in Settings to mirror your Mac's terminal.")
                        .font(.custom("Space Mono", size: 13))
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 40)
                }
            }
        }
        .task { await store.startup() }
        .onOpenURL { url in // the widget: knife://tab/<record name> opens the tab that is waiting
            if url.scheme == "knife", url.host == "tab" { store.openRequest = url.lastPathComponent }
        }
        // Pushes are best-effort (iOS throttles silent ones and drops them in Low Power Mode),
        // so while the app is on screen it also asks: a fetch with a change token is one small request.
        .task(id: phase) {
            guard phase == .active else { return }
            CloudSync.log("foreground") // the log is the only way to see what the phone did
            while !Task.isCancelled {
                await store.refresh()
                try? await Task.sleep(for: .seconds(4))
            }
        }
    }
}
