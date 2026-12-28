# Tethering

Tethering brings a photo into the editor right after the shot. There are two ways:

- **Folder watching.** Lightkiln watches a folder and opens each new photo in it. Any program or network drive can put the
  files there.
- **Camera over USB.** Lightkiln downloads photos from the camera into a folder, and watches that folder.

On iOS only folder watching works. Both ways end in the same place: a new file in a watched folder. The code that talks
to a camera knows nothing about documents or previews.

```mermaid
flowchart LR
  cam[Camera] -->|USB| lib{Platform}
  lib -->|Android| jni[libgphoto2 in the app]
  lib -->|Windows| exe[lightkiln_camera.exe]
  lib -->|Linux, macOS| gp[gphoto2 from the system]
  exe --> inbox[TetherInbox]
  gp --> inbox
  jni --> folder[Save folder]
  inbox --> folder
  other[Other programs] --> folder
  folder --> watcher[TetherWatcher]
  watcher --> list[Photo list]
```

## Folder watching

`TetherWatcher` ([tether_watcher.dart](../lib/services/tether/tether_watcher.dart)) reports each new photo once. Files
that are already there when it starts don't count. A file can appear long before it is complete, so the watcher waits
until the size stays the same for several checks.

`TetherSessionNotifier` and `ShotsNotifier` ([tether_state.dart](../lib/state/tether/tether_state.dart)) add the photo
to the list and select it. If a pointer is down at that moment, the selection waits, because a stroke or a drag must
stay on its photo. While you crop, the editor stays on the current photo.

The import mode (`ImportMode`) decides what happens to RAW and JPEG files with the same name. In sync mode, photos
without edits of their own follow the edits of the current group, and each change you make goes to all of them.

## Cameras

`CameraController` ([camera_controller.dart](../lib/services/camera/camera_controller.dart)) is the interface: find
cameras, start, trigger the shutter, stop. A session is a stream of events: `CameraConnected`, `CameraTakingShot`,
`CameraShotSaved`, `CameraError`, `CameraLost`, and `CameraDisconnected`. `CameraDisconnected` is always the last one,
for every kind of failure.

Which cameras work depends on libgphoto2. A camera must be in its PTP or tethering mode. Only USB is supported, not
Wi-Fi.

### Android

`LibGphoto2AndroidController`
([libgphoto2_android_controller.dart](../lib/services/camera/libgphoto2_android_controller.dart)) uses a method channel
and an event channel. On the other side are Kotlin classes and a small JNI library:

- `UsbCameraManager`
  ([UsbCameraManager.kt](../android/app/src/main/kotlin/com/lightkiln/lightkiln/camera/UsbCameraManager.kt)) finds the USB
  device, asks for permission, and opens it. Android doesn't let native code open USB devices, so the open file
  descriptor is passed on to libgphoto2.
- `GPhoto2Native` ([GPhoto2Native.kt](../android/app/src/main/kotlin/com/lightkiln/lightkiln/camera/GPhoto2Native.kt)) copies
  the camera drivers of libgphoto2 from the assets to the private folder of the app, because libgphoto2 loads them as
  files.
- `LightkilnCameraPlugin`
  ([LightkilnCameraPlugin.kt](../android/app/src/main/kotlin/com/lightkiln/lightkiln/camera/LightkilnCameraPlugin.kt)) runs a session
  as one coroutine: open, wait for events, download, close.

There is one native camera object for the process. A new session waits until the previous one has closed it. Each event
carries the number of its session, so a late event of an old session is ignored.

The libraries in `android/app/src/main/jniLibs/` are prebuilt. [build_android_libs.sh](../scripts/build_android_libs.sh)
builds them again.

### Windows

libgphoto2 needs a different USB driver on Windows, and installing one takes the camera away from Windows itself.
`lightkiln_camera.exe` ([native/camera](../native/camera)) avoids this. It contains the PTP code of libgphoto2, but sends
the commands through Windows Portable Devices (WPD), which works without a driver or administrator rights.

- [main.c](../native/camera/src/main.c) is the program: the session, the event loop, saving, and reconnecting.
- [transport.c](../native/camera/src/transport.c) replaces the USB layer of libgphoto2. It never sends commands that
  delete photos, format the card, reset the camera, or turn it off.
- [channel.h](../native/camera/src/channel.h) is the interface below it. `channel_wpd.cpp` implements it with WPD, and
  `test/fake_camera.c` implements a camera for tests.

It is a separate process, so a crash or a camera that doesn't answer can't stop the editor. Two processes can't use the
camera at the same time, so a search for cameras is ended before a session starts and before the app exits.

### Linux and macOS

`Gphoto2CameraController` starts the `gphoto2` command of the system. Install it with the package manager of your
distribution or with Homebrew. If another program uses the camera, such as the photo import of the desktop, `gphoto2`
can't claim it, and the app says so.

## The protocol of the helper

`lightkiln_camera.exe` takes the arguments of `gphoto2` and prints the same kind of output, so `Gphoto2CameraController`
([gphoto2_camera_controller.dart](../lib/services/camera/gphoto2_camera_controller.dart)) handles both:

```bash
lightkiln_camera --auto-detect
lightkiln_camera --port usb:04da,2382 --capture-tethered --filename %f.%C
```

It saves into the current folder. The differences:

| | `gphoto2` | `lightkiln_camera.exe` |
|---|---|---|
| Take a photo | The signal SIGUSR1 | The line `capture` on standard input |
| Stop | The signal SIGINT | Close standard input, or the line `quit` |
| Camera is gone | The process ends | It prints `Disconnected`, waits, and prints `Connected to …` when the camera is back |
| Photos on the card | Stay, with `--keep` | Stay |

Standard output has one line for each event, and errors go to standard error as `*** Error: <what>: <why>`. Its other
lines are details for the log: what the camera refused, and errors of the driver. The exit codes 3 and 4 mean that
Windows has no media feature, and that no camera was found.

Some cameras keep a tethered photo only in their memory, not on the card. It is released after the file is complete on
the computer, never before. For Fujifilm cameras `gphoto2` runs without `--keep` for the same reason: the memory of the
camera would fill up. When you stop a session, the helper first finishes such a photo if one is arriving. A photo that
is also on the card is cut off at once.

The helper learns about new photos from events. After a reconnection, or when too many events arrived at once, it also
lists the camera and receives what wasn't there at the start. If the camera refuses to list, the helper tries again
later, because an empty list would make every old photo look new.

## The inbox

The processes don't write into the save folder. If a file with the same name exists, `gphoto2` stops and asks a question
that nobody can answer. `TetherInbox` ([tether_inbox.dart](../lib/services/tether/tether_inbox.dart)) gives each session
an empty folder inside the save folder and moves finished photos out of it. `NewFile` picks a free name, so nothing is
overwritten. The watcher ignores inbox folders. If the app was closed in the middle of a session, the next session moves
the photos that were left behind.

## Test without a camera

[build.sh](../native/camera/build.sh) builds the helper on Ubuntu or in WSL. First it builds the program for Linux with
a fake camera and runs [run.py](../native/camera/test/run.py), which plays sessions with the command sets of five
brands: bursts, pulling the cable in the middle of a transfer, name conflicts, a folder that can't be written. Then it
cross-compiles for Windows. [gphoto2_camera_test.dart](../test/gphoto2_camera_test.dart) and
[tether_inbox_test.dart](../test/tether_inbox_test.dart) test the Dart side with a fake process.

## Rules

- Don't delete a photo from a camera, except one that exists only in its memory and is already saved.
- Don't write into the save folder under a fixed name. Use `NewFile`, or the same check in the native code.
- End every session with `CameraDisconnected`. The user interface waits for it.
- Don't read lines from the helper in another language. `gphoto2` runs with `LC_ALL=C`.
