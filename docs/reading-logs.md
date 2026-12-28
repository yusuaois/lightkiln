# Reading a log

[简体中文](reading-logs.zh-CN.md) | English

How to find the cause of a problem in a log that someone sent.

## Get the log

1. Turn on **Settings › Debug › Debug Mode**. While it is off, the log has only the current run and is lost in a crash.
1. Repeat the problem.
1. Save the log with **Settings › About › Report a Problem**. It covers the last week.

**Settings › Debug › View Logs › Export Log** saves the same with older entries. Both files have no personal data:

| In the log | Instead of |
|---|---|
| `<file 1>.nef` | The name of a photo, LUT, or preset. The same name always has the same number |
| `<path 2>` | A folder. `non-ASCII` means that the path has other characters than English letters and digits |
| `<user>`, `<address>`, `<key>`, `<removed>` | User or computer name, custom AI address, key, or serial number, owner, position, email |

The file `debug_log.txt` in `Documents/Lightkiln` has all names. Don't ask for it in public.

## Read it

The log begins with the state at the time of the report: version, system, graphics card, memory, changed settings, and
the open photo with its edits. An entry for each event follows, as `[time] [Tag] message`. Lines without a time belong
to the entry above them.

1. Go to the time of the problem, or search for `failed`, `cannot`, `error`, `exception`, and `damaged`.
1. Read upward to see what the user did: `open`, `started`, `take a photo`.
1. In a stack trace, look for the first `package:lightkiln/`. It has the file and line in the source of that version.

A long task says where it stopped, how long each stage took, and the message of the system:

```text
[Export] "<file 1>.nef" started: png, exposure 0.50, curves, 749 MB used, 14755 MB free
[Export] "<file 1>.nef" still in render after 10.0 s, 3 of 8 blocks, 812 MB used, 14559 MB free
[Export] "<file 1>.nef" failed in write, 6064x4040, 41.3 MB after 6.0 s (decode 2376 ms, …): … No space left on device
```

A task without an end was still running, or it ended with the app. `[Log] left out 620 repeats of: …` replaces a line
that came more than five times in ten seconds.

## Find the problem

| Problem | Search for | Meaning |
|---|---|---|
| A photo doesn't open | `cannot decode` | The error, the size of the file, and its [first bytes](#first-bytes). For a RAW file also camera, format, compression, and size |
| Stripes, or wrong colors | `decoded "` | `damaged data`: the file is broken. `no color matrix`: the decoder doesn't know the colors of the camera. Pink highlights, and `brightest` is not `white`: wrong levels |
| The picture is black or white | `the whole picture is` | The listed edits cause it, or the photo itself. If the line is missing although the histogram was visible, the picture was right, and the graphics driver or the screen is the cause |
| An edit has no effect | `[ViewportRender]`, `Render failed` | The error, the edits, and the stack trace |
| Export fails or hangs | `[Export]` | Stage, error, and memory |
| Camera | `[Camera]`, `[Tether]` | Search, connection, each photo, and what the [camera](#cameras) refused |
| The app closed | `did not close`, `[Exit]`, `[Logcat]`, `[Uncaught]` | See [Crashes](#crashes) |
| Out of memory | `low on memory`, `Out of memory`, `MB used` | Memory at that time, and the task that used it |
| Slow, or not responding | `[Frames]`, `is shown after`, `was finished` | See [Slow frames](#slow-frames). The other two are the time until a photo and the finished picture appeared |
| Edits are lost | `[Sidecar]` | What was read and saved for each photo, and why not |
| AI suggestion | `[AI]` | Provider, model, HTTP status, and the message of the provider |
| Update | `[Update]` | Download, installation, and the end of the log of the setup program |
| HDR merge | `[HDR]`, `[RawMerge]` | Photos, alignment, stage, and error |
| Subject or smart selection | `[Segmentation]`, `[SmartRegion]` | Stage, and why nothing was selected |
| Lens correction | `[LensfunDB]` | Camera and lens of the photo, and what the database has for them |
| Pen pressure | `[Pen]` | Pressure of the first stroke, and the range that the pen reports |
| Presets and LUTs | `[Presets]`, `[LutLibrary]`, `[LutTextureCache]` | The file that can't be read, and why. A LUT that is not installed |
| Photos are missing in the list | `[Import]`, `left out`, `[Permission]` | How many, and why. On Android, whether the app may read files |
| A part of the window is gray, or a button does nothing | `[FlutterError]`, `[Uncaught]` | The error, the widget or file that it is about, and the place in the code |
| Layout or title bar | `[Window]` | Size, orientation, the system bars that are visible, and if the app draws the title bar |

If the lines don't explain it, ask for a screenshot, the photo, and the file `….lightkiln.json` next to it, which has
the edits.

## First bytes

| Bytes | File |
|---|---|
| `FF D8 FF` | JPEG |
| `49 49 2A 00`, `4D 4D 00 2A` | TIFF, DNG, and most other RAW formats |
| `49 49 55 00`, `49 49 52`, `46 55 4A 49` | RW2, ORF, RAF |
| `?? ?? ?? ?? 66 74 79 70` | CR3 if `63 72 78` follows, otherwise HEIC, AVIF, or a video |
| `89 50 4E 47` | PNG |
| `3C` | A web page that was saved as a photo |
| `50 4B 03 04` | ZIP |
| `00 00 00 00` | Usually a copy that was interrupted |
| `nothing` | The file is empty |

`Input/output error` usually means that the end of the file is missing.

## Cameras

`refused command 9404 (…): PTP Device Busy 2019` is the answer of the camera to a command. `2019` is busy,
`2005` not supported, `200f` not allowed, and `2002` a general error, which Panasonic also sends while it is busy.
`Could not claim the USB device (-53)` means that another program uses the camera.

`not supported: 05ac:12a8` in a search is a USB device that isn't a known camera. The first number is the maker: `04a9`
Canon, `04b0` Nikon, `04cb` Fujifilm, `04da` Panasonic, `054c` Sony.

## Slow frames

`[Frames]` tells where the longest frame lost its time:

| Part | The time went to |
|---|---|
| `wait` | Other work on the main thread |
| `build` | Building the interface |
| `queue` | Rendering the photo on the GPU |
| `raster` | Drawing the interface |

## Crashes

A crash leaves no line. The next start logs `the last run did not close`, and the lines above it are the last thing that
happened, such as `open "<file 3>.dng"`.

Android, Windows, and iOS record crashes themselves. A report adds them as `[Exit]`:

- Android: signal 11 or 7 is a wrong memory access, 6 an abort. `low memory` means that the system closed the app.
- Windows: `c0000005` is a wrong memory access, `c0000409` an abort, `c00000fd` a stack overflow, `e06d7363` an uncaught
  C++ exception.
- iOS: only places in a library, without names of functions. iOS hands out the record at the next start. Low memory
  isn't recorded.
- The name of the library tells which part crashed: `lightkiln_raw` is the RAW decoder and `flutter` the engine.
  `vulkan`, `libGLES`, `nvwgf2umx.dll`, `atidxx64.dll`, `amdxx64.dll`, and `igd10….dll` are graphics drivers.

On other systems, ask for the record of the system: `Lightkiln-….ips` in `~/Library/Logs/DiagnosticReports` on macOS,
the output of `coredumpctl info lightkiln` on Linux.

If the app doesn't start on Windows, ask for the entry of `Application Error` in Event Viewer › Windows Logs ›
Application, which has the same facts as `[Exit]`. After an update, also ask for the log of the setup program:
`%LOCALAPPDATA%\yusuaois\Lightkiln\update_install.log`, or `Setup Log ….txt` in `%TEMP%` if the user started it.

## Add a line

- Write `debugPrint('[Tag] …')`, with `logName(path)` for a file, `describeError(error, stack)` for an error, and
  `TaskLog` for a long task. They are in [lib/services/debug](../lib/services/debug).
- `failed`, `cannot`, `error`, `exception`, `could not`, and `damaged` mark an entry as an error. Don't use them for
  anything else.
- Never log each frame or each point of a stroke. Sum them up, like `SlowFrames`.
- Add the line to [log_redactor_test.dart](../test/services/log_redactor_test.dart), which checks that names are removed
  and the rest stays.
