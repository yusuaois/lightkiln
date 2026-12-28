# Machine-learning models

Lightkiln uses two models that run on the device, and one feature that asks an online service:

| Feature | Where it runs | Code |
|---|---|---|
| Subject selection | On the device, EdgeSAM (encoder and decoder) | [sam_session.dart](../lib/services/local/sam_session.dart) |
| Super-resolution | On the device, Real-ESRGAN with a factor of 2 | [sr_service.dart](../lib/services/sr/sr_service.dart) |
| Adjustment suggestions | On the server of a provider that you choose | [ai_color_service.dart](../lib/services/ai/ai_color_service.dart) |

The two local models are ONNX files in `assets/models/` and run with ONNX Runtime through the plugin `onnxruntime_v2`.
No photo leaves the device for them.

## ONNX Runtime

`onnxruntime_v2` is pinned to one exact version in [pubspec.yaml](../pubspec.yaml), without a caret. Several files
depend on that version:

- The plugin sets its list of libraries under a name that the Flutter build doesn't read. On Windows and Linux the
  library would be missing from the app. [windows/CMakeLists.txt](../windows/CMakeLists.txt) and
  [linux/CMakeLists.txt](../linux/CMakeLists.txt) add the install rule and stop the build if the library isn't found.
  The Linux file checks for the exact file name.
- On macOS the plugin contains no library. The [release workflow](../.github/workflows/build_release.yml) downloads it
  and puts it into the app.
- On Android the plugin contains libraries for ARM only. On an x86_64 emulator, both models fail to load.
- On iOS the plugin asks for a library in a way that the Flutter build doesn't read. The app links the official one,
  which [get_onnxruntime_ios.sh](../scripts/get_onnxruntime_ios.sh) downloads, through a Swift package in
  [ios/Packages/OnnxRuntime](../ios/Packages/OnnxRuntime). Both models run on the CPU there, because Core ML hasn't been
  tried on a device.

Without the install rule, Windows loads a different `onnxruntime.dll` from the system folder, which has no functions the
plugin can use. The symptom is `Failed to lookup symbol 'OrtGetApiBase'` in the log.

To change the version, update all of these files together and try both models on every platform. Don't use another ONNX
plugin next to it: two copies of the same native library conflict.

Native objects of the plugin have no finalizers:

- Release every tensor, run options object, and session once, in a `finally` block, where you create it.
- Don't release anything twice. That is a double free, and the app closes.
- Ask a worker isolate to stop before you kill it. `Isolate.kill` doesn't free native memory.

## Subject selection

`SegmentationService` ([segmentation_service.dart](../lib/services/local/segmentation_service.dart)) turns taps on a
subject into a mask:

1. `CanonicalGuide` ([canonical_guide.dart](../lib/services/local/canonical_guide.dart)) renders the retouched photo in
   canonical space, before tone, color, and crop. The mask therefore stays valid when you change those later.
1. The encoder turns this picture into an embedding. This is the slow half. The embedding is kept until the retouched
   photo changes, so a second tap needs only the decoder.
1. The decoder takes the embedding and all points so far. Each point includes or excludes its area.
1. The result is stored as a raster component of the mask, together with the points and the name of the model.

After that it is a mask like any other. See [masks-and-brushes.md](masks-and-brushes.md).

Smart region selection has a similar button, but no model. `SmartRegionService`
([smart_region_service.dart](../lib/services/local/smart_region_service.dart)) grows an area of similar color from the
point you tap and refines its edge with a guided filter.

## Super-resolution

`SrService` doubles the width and height of an exported photo. The preview shows the effect for a small area.

- The picture is cut into square blocks that overlap. The overlap is blended, so that no seams show.
- A whole photo runs in an isolate of its own. Input and output are 8-bit pixels in memory, not textures, because the
  result can be larger than the largest texture of the GPU.
- One photo runs at a time. Others wait.
- `SrService.ensureMemoryFor` estimates the memory from the number of pixels and compares it with what the system has
  available. If it isn't enough, the export stops with `SrInsufficientMemoryException` before it starts to decode.
  Android closes an app that uses too much memory without a warning, so the check also leaves a reserve for the rest of
  the system.
- To cancel, the main isolate writes a byte in shared native memory. The worker reads it before each block, releases its
  objects, and exits. If it doesn't exit in time, it is killed.
- The app measures the speed on the device and uses it to show the expected time in the export dialog.

Super-resolution runs on the encoded, finished picture and before the watermark. Wide-range data doesn't go through it.
Loading the model runs no test inference, because on some Android devices that ends the process.

## Adjustment suggestions

This feature is off until you enter an API key. It then sends one request for each suggestion. You start it from the
editor, or turn on automatic suggestions for photos that arrive from a camera.

The request contains:

- The photo as a JPEG, reduced to the size in the settings (`AISettings.getMaxEdge`). `AIInputRenderer`
  ([ai_input_renderer.dart](../lib/services/ai/ai_input_renderer.dart)) renders it like the preview, with your edits. It
  is encoded again from pixels, so it has no EXIF data and no location.
- The current values of the light, color, and HSL sliders, as text.
- The text you type as the intent, and the language for the answer.
- The name of the model, and your API key in a header.

It doesn't contain the file name, masks, or strokes. The request goes to the endpoint of the chosen provider, or to the
address that you enter for a custom one. `requestAddress` ([ai_api.dart](../lib/services/ai/ai_api.dart)) completes a
base URL such as `https://api.example.com/v1`. `AIProviderPreset`
([ai_providers.dart](../lib/services/ai/ai_providers.dart)) lists the providers, their models, and the fields that each
provider needs in a request. You can also type the name of a model that isn't in the list. When a model rejects the
request (HTTP 400 or 422), the app sends it again without `preferredOptions`. `AIProtocol` has the two supported request
formats.

**Get Model List** in the settings asks the provider for the models that it offers now. `AIModelList`
([ai_model_list.dart](../lib/services/ai/ai_model_list.dart)) sends only your API key, and only when you press the
button. The models of `AIProviderPreset` come first. Models that say they accept no images are left out, and so are
names that show another purpose, such as `tts`. Some providers list only names, so a model in the list may still not
accept a photo. Nothing is saved until you pick a model and press **Save**.

Qwen, Kimi, and Zhipu run separate platforms in and outside China, and an API key may work on only one of them. The
built-in providers use the platforms in China. For a key of another platform, choose **Custom (OpenAI-Compatible)** and
enter the base URL of that platform.

Providers switch old models off. When you take such a model out of the list, add its name to `replacedModels`, so that a
saved choice moves to the default. Leave out the name of a model that still works, because the user may have chosen it.
Use only models that accept images.

The answer is a JSON object with values for the sliders and optional gradients. `AIColorSuggestion` ignores fields that
aren't numbers and limits the others to the range of the slider. A gradient that lacks a field is left out, and the rest
of the suggestion stays. Nothing changes until you accept the suggestion. It then becomes one undo step. A suggestion
belongs to the photo it was made for and is never applied to another.

API keys are stored on the device, in the settings file, without encryption. [files.md](files.md#settings) says where it
is. The exported debug log leaves keys and custom addresses out.
