import UIKit

@main
class AppDelegate: UIResponder, UIApplicationDelegate {
    var window: UIWindow?

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        let w = UIWindow(frame: UIScreen.main.bounds)
        w.rootViewController = MainViewController()
        w.makeKeyAndVisible()
        window = w
        return true
    }
}

final class MainViewController: UIViewController {
    private let status = UILabel()
    private let logView = UITextView()
    private let server = BWServer(port: 8080)

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black

        status.numberOfLines = 0
        status.textColor = .white
        status.font = UIFont.boldSystemFont(ofSize: 14)
        view.addSubview(status)

        logView.isEditable = false
        logView.backgroundColor = UIColor(white: 0.1, alpha: 1)
        logView.textColor = UIColor(red: 0.4, green: 1, blue: 0.4, alpha: 1)
        logView.font = UIFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        view.addSubview(logView)

        Log.sink = { [weak self] line in
            guard let self = self else { return }
            var t = self.logView.text ?? ""
            t += line
            if t.count > 30000 { t = String(t.suffix(20000)) }
            self.logView.text = t
            self.logView.scrollRangeToVisible(NSRange(location: (t as NSString).length, length: 0))
        }

        KeepAlive.shared.start()
        do {
            try server.start()
            status.text = "Blockspatch is running.\nSet Blocksworld's server to http://127.0.0.1:8080\nKeep this app open once, then switch to Blocksworld."
        } catch {
            status.text = "Server failed to start: \(error)"
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let b = view.bounds
        let top = view.safeAreaInsets.top + 8
        status.frame = CGRect(x: 12, y: top, width: b.width - 24, height: 70)
        let y = top + 78
        logView.frame = CGRect(x: 8, y: y, width: b.width - 16, height: b.height - y - view.safeAreaInsets.bottom - 8)
    }
}
