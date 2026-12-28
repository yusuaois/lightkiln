# Development

This page explains how to build Lightkiln, the conventions for code and texts, and what to run before you send a change.
Read [architecture.md](architecture.md) first to find your way in the source.

## Install the tools

| Platform | What you need |
|---|---|
| All | Git, and the Flutter version in [.fvmrc](../.fvmrc). [fvm](https://fvm.app) installs exactly that version |
| Windows | Visual Studio 2022 or later with "Desktop development with C++" |
| Android | Android SDK, NDK, CMake 3.22.1, JDK 17 |
| Linux | See below |
| macOS | Xcode, CMake |
| iOS | Xcode 26 or later, CMake |

On Ubuntu or Debian:

```bash
sudo apt update
sudo apt install git clang cmake ninja-build pkg-config libgtk-3-dev libnotify-dev
```

## Get the source

```bash
git clone https://github.com/yusuaois/lightkiln.git
cd lightkiln
git submodule update --init
git -C third_party/libjxl submodule update --init --depth 1 third_party/highway third_party/brotli third_party/skcms
fvm install
fvm flutter pub get
```

Don't use `--recursive`. libjxl has more submodules, such as test pictures, that the app doesn't need.

| Path | What it is | How it is included |
|---|---|---|
| `third_party/libraw` | Decodes RAW files | Submodule |
| `third_party/libjxl` | Decodes JPEG XL data in DNG files | Submodule with three of its own |
| `assets/lensfun` | Lens database | Submodule |
| `third_party/libdeflate` | Reads and writes deflate data | Copy in the repository |
| `third_party/libgphoto2-headers`, `android/app/src/main/jniLibs` | libgphoto2 for Android | Headers and prebuilt libraries in the repository |
| `assets/models` | ONNX models | Files in the repository |

If you run Flutter without fvm, use the same version, and leave out `fvm` in all commands on this page.

## Build and run

```bash
fvm flutter run -d linux          # or windows, macos
fvm flutter devices               # lists the ids of connected phones
fvm flutter run -d <device-id>
```

A release build uses `fvm flutter build linux`, `windows`, or `apk --release --split-per-abi`. Shaders and decoding are
much slower in a debug build, so judge speed only with `--profile` or `--release`.

### Linux

Nothing else is needed. CMake builds the native library `liblightkiln_raw.so` together with the app. The result is in
`build/linux/x64/release/bundle/`.

### Windows

The native library is built with the app. If CMake finds LibRaw in vcpkg, it uses that one instead of the submodule. The
program for tethering, `lightkiln_camera.exe`, isn't part of this build, because libgphoto2 needs GCC. Without it the build
prints a warning, and everything except the camera connection works. To build it, run this on Ubuntu 24.04 or in WSL,
and then build the app again:

```bash
sudo apt install cmake g++ g++-mingw-w64-x86-64 patch python3
bash native/camera/build.sh
```

### Android

Gradle builds the native library for each processor type. A debug build has the suffix `.debug` in its package name, so
it installs next to a released version. A release build is signed with the debug key unless `android/key.properties`
exists. Tethering uses the prebuilt libraries. [build_android_libs.sh](../scripts/build_android_libs.sh) builds them
again.

### macOS

The native library must be a framework, and the Flutter build doesn't create it. The job `build-macos` in
[build_release.yml](../.github/workflows/build_release.yml) has the steps: build `native/raw_bridge` with CMake, put the
result into `lightkiln_raw.framework`, build the app, copy the framework and the ONNX Runtime library into the app, and sign
it again.

### iOS

This needs a Mac. Download ONNX Runtime once, then run the app in a simulator or on a device:

```bash
bash scripts/get_onnxruntime_ios.sh
fvm flutter run -d <device-id>
```

A device needs a signature: open `ios/Runner.xcworkspace` in Xcode and choose your team in **Signing & Capabilities**.
Don't commit that change. For the package without a signature that a release contains, see the job `build-ios` in
[build_release.yml](../.github/workflows/build_release.yml).

- A build phase of Xcode runs [build_native_library.sh](../ios/build_native_library.sh), which builds the native library
  as a framework.
- iOS lets the app open only its own folder and what the user picked. `FolderAccess`
  ([FolderAccess.swift](../ios/Runner/FolderAccess.swift)) shows the dialog, and stores a bookmark that opens the folder
  again in the next run. Use `pickFolder` and `reopenFolder`
  ([folder_access.dart](../lib/services/files/folder_access.dart)), not the dialog of `file_picker`, on every platform.
- The path of the app's own folder changes with each update. Don't store it.
- The system stops the GPU in the background. An export that fails because of it starts again when the user is back
  ([export_queue_state.dart](../lib/state/export/export_queue_state.dart)).

## Why versions are fixed

- **Flutter.** The shader compiler, the 2D engine, and the Android build tools change with it. Shaders that are correct
  in one version can fail in the next. A newer version can also require a newer Gradle and Android Gradle Plugin. After
  an upgrade, run the whole test suite, and the [device tests](testing.md#on-a-device) on Windows and Android.
- **`onnxruntime_v2`.** Several build files depend on the exact version. See [models.md](models.md#onnx-runtime).
- **Submodules.** They point to a commit. LibRaw decides the colors of every RAW file, so an update can change existing
  edits.
- **Packages.** `pubspec.lock` is in the repository. To update one package, name it:
  `fvm flutter pub upgrade <package>`.

## Code

- Run `fvm flutter analyze`. It must report nothing.
- The Dart code is formatted by hand, with lines up to about 120 columns. Don't run `dart format` on an existing file,
  because it changes hundreds of unrelated lines. For a new file, use `fvm dart format -l 120`.
- Keep edits in the document and rendering in the render graph. [architecture.md](architecture.md#rules) has the rules.
- Release native memory, `ui.Image` objects, and shaders where you create them, in a `finally` block.
- Use `monotonicNow` for time spans. `DateTime.now()` is only for timestamps.
- Check that a photo is still the current one after every `await`, before you write a result.
- Don't show the text of an exception. `userErrorMessage` ([user_error.dart](../lib/services/app/user_error.dart)) turns
  errors into text for people.

### Comments

- Write comments in English, in short sentences.
- State what the reader can't see in the code: the reason, the unit, the coordinate space, the condition under which
  something holds.
- Don't describe history, measurements, or which test covers the code.

### User interface

- Take colors from `AppColors`, text styles from `AppTypography`, and distances from `AppSpacing`, all in
  [lib/core/theme](../lib/core/theme). Don't write literal values.
- The accent color is for selected things, switches that are on, main actions, and keyboard focus.
- Sliders use `TrackedSlider` or `DevelopSliderTile`, which end a drag correctly. See
  [architecture.md](architecture.md#edits-and-transactions).
- Give a page a `PageBar`, not an `AppBar`. On Windows and on Linux desktops such as GNOME, the app draws the title bar
  of the window ([window_frame.dart](../lib/widgets/app/window_frame.dart)), and the `PageBar` is part of it.
- Test a new control in both layouts: the sidebar on a computer and the tabs on a phone.

### Texts and translations

- Every text is in both [en-US.json](../assets/translations/en-US.json) and
  [zh-CN.json](../assets/translations/zh-CN.json), and is read with `tr('key')`. `translation_keys_test.dart` finds
  missing keys. If you don't speak one of the languages, say so in the pull request.
- Use the short, fixed wording that other applications use, such as "Skip This Version". Don't write descriptions or
  spoken sentences. Say what a control does, not how it does it.
- Capitalize buttons, menu items, and titles in title case. A message of one sentence has no period at the end. Write an
  ellipsis as the single character `…`.
- Use one name for one thing. Look for an existing text before you add a new word.
- The section titles in the panels, such as `CURVES`, are constants in `SectionTags` and aren't translated.

### App icon

[tool/app_icons.dart](../tool/app_icons.dart) draws the app icon for all platforms from a few shapes and colors. After a
change, run `fvm flutter test tool/app_icons.dart` and commit the files it writes.

To add an icon style, add a value at the end of `IconStyle`
([icon_style_state.dart](../lib/state/icon_style_state.dart)), its colors to the tool, its name to the translations, an
alias to `AndroidManifest.xml`, and a line to `Runner.rc`. iOS needs only what the tool writes. `icon_style_test.dart`
finds what is missing. Never rename or remove a released style: a phone that uses it would be left without an icon.

`flutter run` starts the app through the alias of the default style. If another one is chosen on the phone, change it
back or uninstall the app first.

## Before you commit

1. Run `fvm flutter analyze`.
1. Run `fvm flutter test`. For a small change, run the tests of that area while you work and the whole suite at the end.
   [testing.md](testing.md) explains the parts.
1. If you changed a shader, a render node, or a cache key, run the [device tests](testing.md#on-a-device).
1. If you changed `native/raw_bridge`, run the [native tests](testing.md#native-code).
1. If you changed the format of the edit file, check that files from older versions still open. See
   [files.md](files.md#migration).
1. If you changed a rule or a behavior that these pages describe, change the page in the same commit.

Commit messages follow [Conventional Commits](https://www.conventionalcommits.org) with a scope, such as
`fix(import): keep the order of selected files`. Common types are `feat`, `fix`, `perf`, `refactor`, `test`, `build`,
and `docs`. The scope is the area of the app, such as `render`, `retouch`, or `android`.

## Release

Only maintainers can release. The workflow **Build & Release** runs when you start it by hand. On `main` or a branch
that begins with `hotfix/` it creates a **draft** release, which only maintainers can see until somebody publishes it.
On any other branch it only builds and tests, and leaves the packages in the artifacts of the run.

1. Raise `version` in [pubspec.yaml](../pubspec.yaml). The Android version code is computed from it.
1. In [CHANGELOG.md](../assets/changelog/CHANGELOG.md), replace the part above the first `---` with the changes of this
   version. The app shows this part. Leave the rest.
1. Push to `main` and start the workflow. The first job, [check_release.sh](../scripts/check_release.sh), stops the run
   if the version or the changelog isn't new.
1. When all jobs are finished, the workflow has created a draft. Install the packages from the draft and try them.
   There is no draft when a package is missing, renamed, or signed with a different key. Installed versions look for
   their update by the end of the file name, so these names can't change.
1. Publish the draft. GitHub creates the tag at that moment. Don't create tags by hand.
