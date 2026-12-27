# Testing

Most mistakes in a renderer don't crash. A wrong cache key, a tile that is shifted by half a pixel, or a shader that a
driver compiles wrongly all give a picture that looks almost right. The tests are built to find these cases: they
compare pixels bit by bit, compare shaders with a reference in Dart, and run long random sessions.

## Host tests

```bash
fvm flutter test                                                     # everything
fvm flutter test test/render/tiles_test.dart                         # one file
fvm flutter test test/render/tiles_test.dart --plain-name "<name>"   # one test
```

These tests need no window, no GPU, and no compiled native library. Flutter draws with its software backend, and the
shaders really run. Tests in `test/lens/` need the submodule `assets/lensfun`.

If other programs use the processor, limit the number of parallel files with `--concurrency`. Some tests have time
limits for a stuck render and can fail on a machine that is overloaded.

| Folder | Subject |
|---|---|
| [test/render](../test/render) | Render graph, cache, tiles, shaders, export, scheduling |
| [test/geometry](../test/geometry) | Forward and inverse mapping, compared with the warp shader |
| [test/persistence](../test/persistence) | Encoding, migration, and safe writing of edit files |
| [test/document](../test/document), [test/registry](../test/registry) | Edits, history, and transactions |
| [test/input](../test/input), [test/retouch](../test/retouch) | Strokes, gestures, spot heal search |
| [test/widgets](../test/widgets) | Panels and layouts |
| [test/services](../test/services), [test/lens](../test/lens) | Updates, settings, lens matching |
| `test/*.dart` | Tests that connect several parts, such as saving, tethering, and live strokes |

[test/helpers](../test/helpers) has the shared parts. `document_samples.dart` and `doc_v2_samples.dart` contain
documents that use every feature. Add new fields and tools there, so that the tests below include them.

## How the renderer is tested

**Reference tests** compute the expected pixels of a shader in Dart with double precision and compare each step. Their
names end in `_reference_test.dart`. Comparing two renders with each other can't replace them: if a GPU compiler
translates a loop wrongly, both renders are wrong in the same way.

**Equality tests** check that two ways to the same picture give the same bits: tiles and the whole layer, a cached and a
new render, export blocks and the preview, a frame of a live stroke and the document with that part of the stroke.
Comparisons between levels allow a tolerance, because a preview works on fewer pixels.
[render-pipeline.md](render-pipeline.md#guarantees) lists the guarantees and their tests.

**Key tests.** [tile_key_test.dart](../test/render/v2/tile_key_test.dart) changes every field that the encoder writes,
one at a time, and checks that the cache key changes. If a field really has no effect on a picture, it is listed with a
reason. By default the test renders a sample of the changes. With the environment variable `LIGHTKILN_FULL_KEY_AUDIT=1` it
renders all of them.

**Source rules.** [architecture_test.dart](../test/architecture_test.dart) searches the source for forms that are
forbidden, such as pixel-center math outside the geometry module or an unregistered shader. It also checks that blocks
which several shaders share are identical.

**Before and after.** If a change must not alter any pixel, record a baseline first:

```bash
LIGHTKILN_BASELINE=/tmp/baseline.json fvm flutter test test/render/v2/pixel_baseline_test.dart   # writes the file
# make the change
LIGHTKILN_BASELINE=/tmp/baseline.json fvm flutter test test/render/v2/pixel_baseline_test.dart   # compares
```

The hashes are valid only for one machine and one Flutter version. Don't commit the file.

To run the tests that use the sample photos with a [wide-range source](render-pipeline.md#wide-range-photos), set
`LIGHTKILN_WIDE` to a factor such as `2`.

## Random tests

A random test takes a fixed seed, makes a sequence of actions, and checks the same statements after each one. It runs
the real notifiers, caches, and files. Only the edges are replaced, such as the decoder or the camera.

| Test | What it does | What must hold |
|---|---|---|
| [render_cache_random_test.dart](../test/render/v2/render_cache_random_test.dart) | Edits, undo, zoom, pan, and live strokes, some with a tiny cache | The render with the cache equals a render without one, bit by bit |
| [schedule_random_test.dart](../test/render/v2/schedule_random_test.dart) | The same, through the real preview, often without waiting for it | When it is idle, the screen equals a new render. "Complete" is reported only for the current document. No image or task is left over |
| [auto_mask_random_test.dart](../test/render/v2/auto_mask_random_test.dart) | Strokes with Auto Mask, new tolerances, live strokes, and other edits | The render with the cache equals the render of a copy that shares no objects with the document |
| [autosave_random_test.dart](../test/autosave_random_test.dart) | Edits while drives disappear and other programs change files | No edit is lost, and no foreign file is overwritten |
| [sync_mode_random_test.dart](../test/sync_mode_random_test.dart) | Sync mode with photos arriving | Only photos that follow the group change |
| [one_photo_per_drag_random_test.dart](../test/widgets/one_photo_per_drag_random_test.dart) | Drags interrupted by new photos, undo, and other tools | A drag changes one photo and makes one history entry |
| [filter_random_test.dart](../test/widgets/filter_random_test.dart) | Filters, ratings, and selection | Hidden photos aren't touched |

The last two compare the app with a small model that contains only the rules.

A failure prints the seed, the step, and the actions so far, so you can repeat it exactly. To run longer sequences, use
the constant at the top of the file:

```bash
fvm flutter test test/render/v2/render_cache_random_test.dart --dart-define=RANDOM_STEPS=500
```

## On a device

The host uses the Skia backend, while Android uses Impeller and the compiler of the phone. Run these after every change
to a shader or a render node:

```bash
fvm flutter run test/device/render_v2_device_suite.dart -d <device-id>
fvm flutter run test/device/render_v2_device_suite.dart -d windows --dart-define=SUITE=cache,sched
```

[render_v2_device_suite.dart](../test/device/render_v2_device_suite.dart) runs the render tests in one build. `SUITE`
selects groups, and the comment at the top explains each one. A single test file also runs with `flutter run`. Keep the
phone unlocked with the screen on. The result is in the console. The file name has no `_test` at the end, so that
`flutter test` doesn't run these tests a second time.

A test that also runs on a device can't read environment variables. Use `--dart-define` for its parameters.

## Tests that need a RAW file

The repository has no RAW files. Tests that need one are skipped until you give them a path to your own. First build the
app, so that the native library exists.

| Test | Parameters |
|---|---|
| [raw_bridge_smoke_test.dart](../test/raw_bridge_smoke_test.dart) | `LIGHTKILN_RAW_SAMPLE`: one RAW file. The folder with the native library must be in `LD_LIBRARY_PATH`, or in `PATH` on Windows |
| [raw_bridge_s0_test.dart](../test/raw_bridge_s0_test.dart) | `LIGHTKILN_RAW_LIB`: path of the native library. `LIGHTKILN_RAW_SAMPLES`: a folder with RAW files |
| [raw_merge_native_test.dart](../test/raw_merge_native_test.dart) | `LIGHTKILN_RAW_LIB`, and `LIGHTKILN_MERGE_SAMPLES`: a folder with one bracketed series |
| [raw_decode_device_suite.dart](../test/device/raw_decode_device_suite.dart) | `RAW_SUPPORTED` and `RAW_UNSUPPORTED` as `--dart-define`: paths separated by `;` |

The first three read environment variables. The two with `LIGHTKILN_RAW_LIB` also accept the same names as `--dart-define`.
On Linux:

```bash
export LIGHTKILN_RAW_LIB=$PWD/build/linux/x64/release/bundle/lib/liblightkiln_raw.so
LIGHTKILN_RAW_SAMPLES=~/raw-samples fvm flutter test test/raw_bridge_s0_test.dart
```

## Native code

```bash
cmake -S native/raw_bridge -B build_native/raw_test -G Ninja -DCMAKE_BUILD_TYPE=Release -DLIGHTKILN_RAW_TESTS=ON
cmake --build build_native/raw_test
ctest --test-dir build_native/raw_test --output-on-failure
```

On Windows, use `-G "Visual Studio 17 2022" -A x64`, and add `--config Release` to the second and `-C Release` to the
third command.

The tests in [native/raw_bridge/test](../native/raw_bridge/test) cover compression, JPEG XL, wide-range DNG files, and
merging. They make their own data. `merge_job_test write <folder>` saves such a series as DNG files, which you can use
as `LIGHTKILN_MERGE_SAMPLES`.

The program for tethering has its own test with a fake camera. See [tethering.md](tethering.md#test-without-a-camera).

## Performance

The scripts in [tool/perf](../tool/perf) run the app or a part of it in profile mode and write measurements as JSON. The
comment at the top of each file lists its parameters.

| Script | Measures |
|---|---|
| `s8_perf_main.dart` | The whole app with documents of different sizes: opening, dragging a slider, zooming, painting, undo |
| `export_perf_main.dart` | Time and memory of an export |
| `v2_render_probe_main.dart` | The renderer alone |
| `spot_score_probe_main.dart`, `spot_whole_probe_main.dart` | The search for spot heal |
| `pen_rate_main.dart` | How often a pen reports its position |

```bash
fvm flutter run --profile -d <device-id> -t tool/perf/s8_perf_main.dart \
  --dart-define=S8_SOURCE=<photo> --dart-define=S8_WORK=<folder>
```

- Start [android_watchdog.ps1](../tool/perf/android_watchdog.ps1) on the computer before you measure on a phone. It
  closes the app when the memory of the phone runs low. Without it the phone can freeze.
- Measure the old and the new code in the same session, on the same device, with the window visible. Don't compare with
  numbers from another day.
- Repeat a scene several times with different content. The cache answers a repeated render at once.

## Write a test

- Test the behavior that a rule protects, and check that the test fails when you break the rule.
- Compare numbers against a source other than the code under test: a formula, a reference in Dart, or a second path.
- Remove temporary folders with `deleteTempDir`, or `deleteTempDirIn` inside `testWidgets`
  ([temp_dir.dart](../test/helpers/temp_dir.dart)). On Windows a file that is still open can't be deleted.
- Real file access inside `testWidgets` continues only while the test alternates `tester.runAsync` and `tester.pump`.
- Don't edit `test/fixtures/sidecar_v1/`. These files are the record of how version 1 looked, and nothing can create
  them again.
