import Flutter
import Photos
import PhotosUI
import UniformTypeIdentifiers

/// The photo library of the system, and copies of its photos: the app opens photos by path, which the library doesn't
/// have.
final class PhotoLibrary {
  /// Marks a copy with the id of its photo, unless it has edits from Photos: those can change.
  private static let mark = "com.lightkiln.photo"

  private let channel: FlutterMethodChannel
  private let reading = DispatchQueue(label: "photos", qos: .userInitiated, attributes: .concurrent)
  private let copying = DispatchQueue(label: "photo copies", qos: .userInitiated)

  /// The copies by the id of the photo, as read by the call `copied`. Used on [copying].
  private var copies: [String: URL] = [:]

  /// The download that is running. Used on the main thread.
  private var download: Download?

  static func register(with messenger: FlutterBinaryMessenger) {
    let library = PhotoLibrary(FlutterMethodChannel(name: "lightkiln/photo_library", binaryMessenger: messenger))
    library.channel.setMethodCallHandler { call, result in library.handle(call, result) }
  }

  private init(_ channel: FlutterMethodChannel) {
    self.channel = channel
  }

  private func handle(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) {
    let arguments = call.arguments as? [String: Any] ?? [:]
    let answer = { (value: Any?) in DispatchQueue.main.async { result(value) } }
    switch call.method {
    case "access":
      // Asks the user only the first time.
      PHPhotoLibrary.requestAuthorization(for: .readWrite) { answer(Self.name(of: $0)) }
    case "select":
      guard let screen = UIViewController.front else { return result(nil) }
      PHPhotoLibrary.shared().presentLimitedLibraryPicker(from: screen) { _ in answer(nil) }
    case "list":
      reading.async { answer(self.list()) }
    case "thumbnail":
      let (id, width, quick) = (arguments["id"] as! String, arguments["width"] as! Int, arguments["quick"] as! Bool)
      reading.async { self.thumbnail(id, width, quick) { answer($0.map(FlutterStandardTypedData.init(bytes:))) } }
    case "space":
      let home = URL(fileURLWithPath: NSHomeDirectory())
      let space = try? home.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
      result(space?.volumeAvailableCapacityForImportantUsage)
    case "copied":
      let folder = URL(fileURLWithPath: arguments["folder"] as! String)
      copying.async {
        let copies = Self.copies(in: folder)
        self.copies = copies
        answer(Array(copies.keys))
      }
    case "copy":
      let (id, folder) = (arguments["id"] as! String, URL(fileURLWithPath: arguments["folder"] as! String))
      let download = Download()
      self.download = download
      copying.async {
        do {
          answer(try self.copy(id, to: folder, with: download))
        } catch {
          answer(FlutterError(code: "photos", message: "\(error)", details: nil))
        }
      }
    case "cancel":
      download?.cancel()
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private static func name(of status: PHAuthorizationStatus) -> String {
    switch status {
    case .authorized: return "all"
    case .limited: return "some"
    default: return "none"
    }
  }

  // MARK: Reading

  /// All photos, newest first, as columns, because a list of objects takes long to send. An album has the positions of
  /// its photos.
  private func list() -> [String: Any] {
    let options = PHFetchOptions()
    options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
    options.predicate = NSPredicate(format: "mediaType == %d", PHAssetMediaType.image.rawValue)

    var raw = Set<String>()
    let rawAlbum = Self.collections(.smartAlbum, .smartAlbumRAW).first
    if let rawAlbum { Self.each(rawAlbum, options) { raw.insert($0.localIdentifier) } }

    var ids: [String] = [], names: [String] = [], times: [Int64] = []
    var widths: [Int32] = [], heights: [Int32] = [], isRaw: [UInt8] = []
    var positions: [String: Int32] = [:]
    // Only this property has the name without a request for each photo.
    let filename = NSSelectorFromString("filename")
    PHAsset.fetchAssets(with: options).enumerateObjects { asset, i, _ in
      let id = asset.localIdentifier
      positions[id] = Int32(i)
      ids.append(id)
      names.append((asset.responds(to: filename) ? asset.value(forKey: "filename") as? String : nil) ?? "")
      times.append(Int64((asset.creationDate?.timeIntervalSince1970 ?? 0) * 1000))
      widths.append(Int32(asset.pixelWidth))
      heights.append(Int32(asset.pixelHeight))
      isRaw.append(raw.contains(id) ? 1 : 0)
    }

    let smart = [PHAssetCollectionSubtype.smartAlbumFavorites, .smartAlbumRAW, .smartAlbumScreenshots]
    let own = Self.collections(.album, .any).filter {
      // These have only smaller copies.
      ![.albumCloudShared, .albumMyPhotoStream].contains($0.assetCollectionSubtype)
    }
    let albums = (smart.flatMap { Self.collections(.smartAlbum, $0) } + own).map { album -> [String: Any] in
      var photos: [Int32] = []
      Self.each(album, options) { if let i = positions[$0.localIdentifier] { photos.append(i) } }
      return ["id": album.localIdentifier, "name": album.localizedTitle ?? "", "photos": Self.data(photos)]
    }
    return [
      // Not separated by zeros: Flutter on iOS sends only what is before the first one.
      "ids": ids.joined(separator: "\u{1F}"), "names": names.joined(separator: "\u{1F}"),
      "times": FlutterStandardTypedData(int64: times.withUnsafeBufferPointer { Data(buffer: $0) }),
      "widths": Self.data(widths), "heights": Self.data(heights),
      "raw": FlutterStandardTypedData(bytes: Data(isRaw)), "albums": albums,
    ]
  }

  private static func collections(
    _ type: PHAssetCollectionType, _ subtype: PHAssetCollectionSubtype
  ) -> [PHAssetCollection] {
    let found = PHAssetCollection.fetchAssetCollections(with: type, subtype: subtype, options: nil)
    return found.objects(at: IndexSet(integersIn: 0..<found.count))
  }

  private static func each(_ album: PHAssetCollection, _ options: PHFetchOptions, _ body: @escaping (PHAsset) -> Void) {
    PHAsset.fetchAssets(in: album, options: options).enumerateObjects { asset, _, _ in body(asset) }
  }

  private static func data(_ numbers: [Int32]) -> FlutterStandardTypedData {
    FlutterStandardTypedData(int32: numbers.withUnsafeBufferPointer { Data(buffer: $0) })
  }

  /// An upright JPEG. With [quick] only what is on the device, which can be small and blurred.
  private func thumbnail(_ id: String, _ width: Int, _ quick: Bool, _ done: @escaping (Data?) -> Void) {
    guard let photo = Self.photo(id) else { return done(nil) }
    let options = PHImageRequestOptions()
    options.deliveryMode = quick ? .fastFormat : .highQualityFormat
    options.resizeMode = .fast
    options.isNetworkAccessAllowed = !quick
    let size = CGSize(width: width, height: width * photo.pixelHeight / max(1, photo.pixelWidth))
    PHImageManager.default().requestImage(
      for: photo, targetSize: size, contentMode: .aspectFit, options: options
    ) { image, _ in
      self.reading.async { done(image?.jpegData(compressionQuality: 0.85)) }
    }
  }

  private static func photo(_ id: String) -> PHAsset? {
    PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject
  }

  // MARK: Copying

  /// Puts a photo into [folder] and returns its path, and whether the copy is new. An older copy is used again, because
  /// the edits are next to it.
  private func copy(_ id: String, to folder: URL, with download: Download) throws -> [Any] {
    guard let photo = Self.photo(id) else { throw CocoaError(.fileNoSuchFile) }
    let resources = PHAssetResource.assetResources(for: photo)
    let raw = resources.first {
      [.photo, .alternatePhoto].contains($0.type) && Self.type(of: $0).conforms(to: .rawImage)
    }
    guard let original = raw ?? resources.first(where: { $0.type == .photo }) else { throw CocoaError(.fileNoSuchFile) }
    // What the user made of it in Photos.
    let edited = raw == nil ? resources.first { $0.type == .fullSizePhoto } : nil

    let files = FileManager.default
    try files.createDirectory(at: folder, withIntermediateDirectories: true)
    if edited == nil, let copy = copies[id], files.fileExists(atPath: copy.path) { return [copy.path, false] }

    var file = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? files.removeItem(at: file) }
    try download.save(edited ?? original, to: file) { part in
      DispatchQueue.main.async { self.channel.invokeMethod("progress", arguments: part) }
    }
    let name = original.originalFilename as NSString
    var suffix = name.pathExtension
    if raw == nil {
      let type = Self.type(of: edited ?? original)
      if let known = [UTType.jpeg, .png, .tiff, .webP, .bmp].first(where: type.conforms(to:)) {
        if UTType(filenameExtension: suffix) != known {
          suffix = known == .jpeg ? "jpg" : known.preferredFilenameExtension!
        }
      } else {
        // HEIC and others that the app cannot decode.
        let jpeg = file.appendingPathExtension("jpg")
        try Self.convert(file, to: jpeg)
        try files.removeItem(at: file)
        file = jpeg
        suffix = "jpg"
      }
    }

    var values = URLResourceValues()
    values.isExcludedFromBackup = true // It can be copied again.
    try file.setResourceValues(values)
    if edited == nil { _ = id.withCString { setxattr(file.path, Self.mark, $0, strlen($0), 0, 0) } }
    let photos = try files.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).filter {
      !["json", "xmp"].contains($0.pathExtension.lowercased()) // The edits.
    }
    // A name is used only once, whatever the extension: the import would take a JPG and a RAW file of the same name for
    // one photo.
    let named = Dictionary(grouping: photos) { $0.deletingPathExtension().lastPathComponent.lowercased() }
    var n = 0
    while true {
      let free = name.deletingPathExtension + (n == 0 ? "" : "_\(n)")
      guard let taken = named[free.lowercased()] else {
        let target = folder.appendingPathComponent(free + (suffix.isEmpty ? "" : ".\(suffix)"))
        try files.moveItem(at: file, to: target)
        if edited == nil { copies[id] = target }
        return [target.path, true]
      }
      if let same = taken.first(where: { files.contentsEqual(atPath: file.path, andPath: $0.path) }) {
        return [same.path, false]
      }
      n += 1
    }
  }

  private static func type(of resource: PHAssetResource) -> UTType {
    UTType(resource.uniformTypeIdentifier) ?? .data
  }

  private static func copies(in folder: URL) -> [String: URL] {
    var copies: [String: URL] = [:]
    for file in (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] {
      var id = [UInt8](repeating: 0, count: 128)
      let length = getxattr(file.path, mark, &id, id.count, 0, 0)
      if length > 0 { copies[String(decoding: id[..<length], as: UTF8.self)] = file }
    }
    return copies
  }

  /// Keeps the camera data, the orientation and the color profile.
  private static func convert(_ file: URL, to jpeg: URL) throws {
    guard let source = CGImageSourceCreateWithURL(file as CFURL, nil),
      let target = CGImageDestinationCreateWithURL(jpeg as CFURL, UTType.jpeg.identifier as CFString, 1, nil)
    else { throw CocoaError(.fileReadCorruptFile) }
    let quality = [kCGImageDestinationLossyCompressionQuality: 1] as CFDictionary
    CGImageDestinationAddImageFromSource(target, source, CGImageSourceGetPrimaryImageIndex(source), quality)
    guard CGImageDestinationFinalize(target) else { throw CocoaError(.fileWriteUnknown) }
  }
}

/// Gets the file of a photo, which the system downloads from iCloud if needed. Sometimes it never says that it has
/// finished, so [cancel] ends this without waiting for it.
private final class Download {
  private let state = NSCondition()
  private var ended = false
  private var failure: Error?

  /// [onProgress] gets the part that is downloaded, and nil for data that arrives.
  func save(_ resource: PHAssetResource, to file: URL, onProgress: @escaping (Double?) -> Void) throws {
    FileManager.default.createFile(atPath: file.path, contents: nil)
    let output = try FileHandle(forWritingTo: file)
    defer { try? output.close() }
    let options = PHAssetResourceRequestOptions()
    options.isNetworkAccessAllowed = true
    options.progressHandler = { onProgress($0) }
    let manager = PHAssetResourceManager.default()
    let request = manager.requestData(for: resource, options: options) { data in
      self.write(data, to: output)
      onProgress(nil)
    } completionHandler: { error in
      self.end(error)
    }

    state.lock()
    while !ended { state.wait() }
    state.unlock()
    if let failure {
      manager.cancelDataRequest(request)
      throw failure
    }
  }

  func cancel() {
    end(CocoaError(.userCancelled))
  }

  private func write(_ data: Data, to output: FileHandle) {
    state.lock()
    defer { state.unlock() }
    guard !ended else { return } // The file may be closed.
    do { try output.write(contentsOf: data) } catch { stop(error) }
  }

  private func end(_ error: Error?) {
    state.lock()
    defer { state.unlock() }
    if !ended { stop(error) }
  }

  /// With [state] locked.
  private func stop(_ error: Error?) {
    ended = true
    failure = error
    state.signal()
  }
}
