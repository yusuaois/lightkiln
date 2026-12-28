import Flutter
import UIKit
import UniformTypeIdentifiers

/// Lets the user pick a folder, and opens it again in later runs.
///
/// Files are read and written by path, which works only in the folder of the app and in folders the user picked. The
/// system forgets the access to those when the app ends, but a bookmark brings it back.
final class FolderAccess: NSObject, UIDocumentPickerDelegate, UIAdaptivePresentationControllerDelegate {
  /// Folders with the last picked first, each with its `path` and `bookmark`.
  private static let storage = "folder_bookmarks"
  private static let kept = 20

  /// Reading bookmarks can wait for a network drive.
  private let queue = DispatchQueue(label: "folders")

  /// Folders open in this run. They stay open: a photo in them may be shown or saved at any time.
  private var open = Set<String>()

  /// Answers Dart when the dialog closes.
  private var answer: FlutterResult?

  static func register(with messenger: FlutterBinaryMessenger) {
    let access = FolderAccess()
    FlutterMethodChannel(name: "lightkiln/folders", binaryMessenger: messenger).setMethodCallHandler { call, result in
      switch call.method {
      case "pick":
        access.pick(startingAt: call.arguments as? String, result)
      case "open":
        let path = call.arguments as! String
        access.queue.async {
          let found = access.reopen(path)
          DispatchQueue.main.async { result(found) }
        }
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  private func pick(startingAt folder: String?, _ result: @escaping FlutterResult) {
    finish(nil)
    guard let screen = UIViewController.front else { return result(nil) }
    answer = result
    let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder])
    picker.delegate = self
    picker.presentationController?.delegate = self
    if let folder { picker.directoryURL = URL(fileURLWithPath: folder, isDirectory: true) }
    screen.present(picker, animated: true)
  }

  func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
    guard let folder = urls.first else { return finish(nil) }
    queue.async {
      self.start(folder)
      DispatchQueue.main.async { self.finish(folder.path) }
    }
  }

  func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
    finish(nil)
  }

  // Closed with a swipe, which the dialog itself may not report.
  func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
    finish(nil)
  }

  private func finish(_ path: String?) {
    answer?(path)
    answer = nil
  }

  /// The path of a folder picked earlier. It changes when the folder was moved or the app updated. Nil when the folder
  /// is gone.
  private func reopen(_ path: String) -> String? {
    let folder = saved.first { $0["path"] as? String == path }
    if !open.contains(path), let bookmark = folder?["bookmark"] as? Data {
      var stale = false
      guard let folder = try? URL(resolvingBookmarkData: bookmark, bookmarkDataIsStale: &stale) else { return nil }
      start(folder)
      return exists(folder.path) ? folder.path : nil
    }
    return exists(path) ? path : nil
  }

  private func start(_ folder: URL) {
    // Returns false for the folder of the app, which needs no access.
    if !open.contains(folder.path), folder.startAccessingSecurityScopedResource() { open.insert(folder.path) }
    guard let bookmark = try? folder.bookmarkData(options: .minimalBookmark) else { return }
    let others = saved.filter { $0["path"] as? String != folder.path }
    UserDefaults.standard.set(
      Array(([["path": folder.path, "bookmark": bookmark]] + others).prefix(Self.kept)), forKey: Self.storage)
  }

  private var saved: [[String: Any]] {
    UserDefaults.standard.array(forKey: Self.storage) as? [[String: Any]] ?? []
  }

  private func exists(_ path: String) -> Bool {
    var isFolder: ObjCBool = false
    return FileManager.default.fileExists(atPath: path, isDirectory: &isFolder) && isFolder.boolValue
  }
}

extension UIViewController {
  /// The one that covers all others and can show a dialog.
  static var front: UIViewController? {
    let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    var front = scenes.compactMap(\.keyWindow).first?.rootViewController
    while let next = front?.presentedViewController { front = next }
    return front
  }
}
