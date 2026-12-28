import Flutter
import Photos

/// Adds exported photos to the photo library of the system. This needs less than reading it: the user is asked
/// separately.
enum PhotoSaver {
  static func register(with messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(name: "lightkiln/photo_saver", binaryMessenger: messenger)
    channel.setMethodCallHandler { call, result in
      switch call.method {
      case "access":
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
          DispatchQueue.main.async { result(status == .authorized || status == .limited) }
        }
      case "add":
        let file = URL(fileURLWithPath: call.arguments as! String)
        PHPhotoLibrary.shared().performChanges {
          let options = PHAssetResourceCreationOptions()
          options.originalFilename = file.lastPathComponent
          options.shouldMoveFile = true
          PHAssetCreationRequest.forAsset().addResource(with: .photo, fileURL: file, options: options)
        } completionHandler: { added, error in
          let failure = FlutterError(code: "photos", message: error?.localizedDescription, details: nil)
          DispatchQueue.main.async { result(added ? nil : failure) }
        }
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }
}
