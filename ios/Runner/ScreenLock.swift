import Flutter
import UIKit

/// Keeps the screen on while the app exports or merges: the system stops the GPU when it locks the screen.
enum ScreenLock {
  static func register(with messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(name: "lightkiln/screen_lock", binaryMessenger: messenger)
    channel.setMethodCallHandler { call, result in
      switch call.method {
      case "keepOn":
        UIApplication.shared.isIdleTimerDisabled = call.arguments as? Bool ?? false
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }
}

/// Asks for more time when the user leaves the app. The system stops it a few seconds later otherwise, possibly while
/// it still saves edits.
final class BackgroundTime {
  private var task = UIBackgroundTaskIdentifier.invalid

  init() {
    let center = NotificationCenter.default
    center.addObserver(
      self, selector: #selector(begin), name: UIApplication.didEnterBackgroundNotification, object: nil)
    center.addObserver(self, selector: #selector(end), name: UIApplication.willEnterForegroundNotification, object: nil)
  }

  @objc private func begin() {
    end()
    task = UIApplication.shared.beginBackgroundTask { [weak self] in self?.end() }
  }

  @objc private func end() {
    guard task != .invalid else { return }
    UIApplication.shared.endBackgroundTask(task)
    task = .invalid
  }
}
