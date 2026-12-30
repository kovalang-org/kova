import UIKit
import Kova_probe

final class App: UIResponder, UIApplicationDelegate {
    func application(_ app: UIApplication, configurationForConnecting session: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let config = UISceneConfiguration(name: nil, sessionRole: session.role)
        config.delegateClass = Scene.self
        return config
    }
}

final class Scene: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
    let label = UILabel()
    let dir = NSHomeDirectory() + "/Documents"
    var left = false

    func show(_ text: String) {
        label.text = text
        print(text)
        try! text.write(toFile: dir + "/state", atomically: true, encoding: .utf8)
    }

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
        let w = UIWindow(windowScene: scene as! UIWindowScene)
        window = w
        w.rootViewController = UIViewController()
        label.textAlignment = .center
        label.numberOfLines = 0
        label.backgroundColor = .systemBackground
        w.rootViewController!.view = label
        w.makeKeyAndVisible()
        for name in ["ready", "resume", "panic"] { try? FileManager.default.removeItem(atPath: dir + "/" + name) }
        show("Checking HTTPS")
        DispatchQueue.global().async { [dir] in
            let url = ProcessInfo.processInfo.environment["PROBE_URL"] ?? "https://example.com/"
            let status = https_read(url, url.utf8.count)
            guard status == 200 else {
                DispatchQueue.main.async { self.show("HTTPS failed: \(status)") }
                return
            }
            // Keep the diagnostic in the app container even without a debugger.
            let fd = open(dir + "/panic", O_WRONLY | O_CREAT | O_TRUNC, 0o600)
            guard fd >= 0, dup2(fd, STDERR_FILENO) == STDERR_FILENO else { fatalError("stderr") }
            if fd != STDERR_FILENO { close(fd) }
            activity(dir, dir.utf8.count)
        }
        Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { timer in
            if FileManager.default.fileExists(atPath: self.dir + "/ready") {
                timer.invalidate()
                self.show("HTTPS passed. Switch apps, then return.")
            }
        }
    }

    func sceneDidEnterBackground(_ scene: UIScene) {
        if label.text == "HTTPS passed. Switch apps, then return." {
            left = true
            show("Background")
        }
    }

    func sceneDidBecomeActive(_ scene: UIScene) {
        if left {
            left = false
            let token = ProcessInfo.processInfo.environment["PROBE_RUN"]
            show(token.map { "Resumed " + $0 } ?? "Resumed")
            try! Data().write(to: URL(fileURLWithPath: dir + "/resume"))
        }
    }
}

UIApplicationMain(CommandLine.argc, CommandLine.unsafeArgv, nil, NSStringFromClass(App.self))
