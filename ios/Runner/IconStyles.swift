import Flutter
import UIKit

/// Changes the icon of the app. `Assets.xcassets` has an icon for each style, `AppIcon-<style>`, except for the
/// default, which is `AppIcon`.
enum IconStyles {
  static func register(with messenger: FlutterBinaryMessenger) {
    FlutterMethodChannel(name: "lightkiln/icon", binaryMessenger: messenger).setMethodCallHandler { call, result in
      let app = UIApplication.shared
      switch call.method {
      case "get":
        result(app.alternateIconName?.replacingOccurrences(of: "AppIcon-", with: ""))
      case "set":
        // The system tells the user about the change.
        app.setAlternateIconName((call.arguments as? String).map { "AppIcon-\($0)" }) { error in
          result(error.map { FlutterError(code: "icon", message: $0.localizedDescription, details: nil) })
        }
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }
}
