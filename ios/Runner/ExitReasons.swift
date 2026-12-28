import Flutter
import MetricKit

/// Keeps the reports of the system about crashes and hangs, for problem reports.
///
/// The system hands them out once, at the start after a crash, while a problem report may be written days later.
final class ExitReasons: NSObject, MXMetricManagerSubscriber {
  private static let kept = 3

  private let folder = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
    .appendingPathComponent("exit_reasons", isDirectory: true)

  static func register(with messenger: FlutterBinaryMessenger) {
    let reasons = ExitReasons()
    MXMetricManager.shared.add(reasons)
    let channel = FlutterMethodChannel(name: "lightkiln/exit_reasons", binaryMessenger: messenger)
    channel.setMethodCallHandler { call, result in
      switch call.method {
      case "recent":
        result(reasons.files().compactMap { file -> [String: Any]? in
          guard let time = Int(file.deletingPathExtension().lastPathComponent),
            let report = try? String(contentsOf: file, encoding: .utf8)
          else { return nil }
          return ["time": time, "report": report]
        })
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  func didReceive(_ payloads: [MXDiagnosticPayload]) {
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    for payload in payloads
    where !(payload.crashDiagnostics ?? []).isEmpty || !(payload.hangDiagnostics ?? []).isEmpty {
      let time = Int(payload.timeStampEnd.timeIntervalSince1970 * 1000)
      try? payload.jsonRepresentation().write(to: folder.appendingPathComponent("\(time).json"))
    }
    files().dropFirst(Self.kept).forEach { try? FileManager.default.removeItem(at: $0) }
  }

  /// The newest first.
  private func files() -> [URL] {
    let all = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
    return all.sorted { $0.lastPathComponent > $1.lastPathComponent }
  }
}
