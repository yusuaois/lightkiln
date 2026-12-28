// swift-tools-version: 5.9
import PackageDescription

// Links the ONNX Runtime that scripts/get_onnxruntime_ios.sh downloads. Dart looks up its functions in the running
// program.
let package = Package(
  name: "OnnxRuntime",
  platforms: [.iOS("15.1")],
  products: [
    .library(name: "OnnxRuntime", targets: ["OnnxRuntimeExport"]),
  ],
  targets: [
    .target(
      name: "OnnxRuntimeExport",
      dependencies: ["onnxruntime"],
      linkerSettings: [.linkedLibrary("c++"), .linkedFramework("CoreML"), .linkedFramework("Foundation")]
    ),
    .binaryTarget(name: "onnxruntime", path: "onnxruntime.xcframework"),
  ]
)
