import UIKit
import SwiftUI
import AVFoundation
import CarPlay

@main
class AppDelegate: UIResponder, UIApplicationDelegate {

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        CrashNote.install()
        IceLog.started()
        // Long-form video: the AirPlay menu offers Apple TVs first, like the TV and YouTube apps.
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback, policy: .longFormVideo)
        StreamProxy.cleanUpOldCaches()
        _ = Downloads.shared          // picks up downloads iOS kept going while Ice was closed
        return true
    }

    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        guard identifier == Downloads.sessionID else { completionHandler(); return }
        Downloads.shared.backgroundCompletion = completionHandler
    }

    func application(_ application: UIApplication,
                     configurationForConnecting connectingSceneSession: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let role = connectingSceneSession.role
        if role == .carTemplateApplication {
            let config = UISceneConfiguration(name: "CarPlay", sessionRole: role)
            config.delegateClass = CarPlaySceneDelegate.self
            return config
        }
        let config = UISceneConfiguration(name: "Default Configuration", sessionRole: role)
        config.delegateClass = PhoneSceneDelegate.self
        return config
    }
}

class PhoneSceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?

    func scene(_ scene: UIScene,
               willConnectTo session: UISceneSession,
               options connectionOptions: UIScene.ConnectionOptions) {
        guard let windowScene = scene as? UIWindowScene else { return }
        let window = UIWindow(windowScene: windowScene)
        window.rootViewController = UIHostingController(
            rootView: RootView()
                .environmentObject(AppState.shared)
                .environmentObject(PlaybackManager.shared)
        )
        window.makeKeyAndVisible()
        self.window = window
    }
}
