# Files

Lightkiln never writes to a photo. Edits go to a file next to it, and everything else that the app keeps goes to its own
folders. This page describes those files and the rules for reading and writing them.

| What | Where |
|---|---|
| Edits of `IMG_1.ARW` | `IMG_1.ARW.lightkiln.json`, next to the photo |
| Large masks of the same photo | `IMG_1.ARW.lightkiln.assets/`, next to the photo |
| Presets | `Lightkiln/presets/` in the documents folder, as `.xmp` |
| Watermark pictures | `Lightkiln/custom_watermarks/` in the documents folder |
| LUTs | `luts/` in the support folder of the app, as `.cube` or `.vlt` |
| Lens database | `lensfun/` in the support folder of the app |
| Photos picked from the library | `Photos/`, only on iOS. See [Photo library of iOS](#photo-library-of-ios) |
| Settings | See [Settings](#settings) |

On Android and iOS, both folders are private to the app. On iOS, `Lightkiln/` is the documents folder itself: the Files
app shows it under this name. A Linux desktop may have no documents folder. Presets and watermark pictures are in the
support folder then.

The code for edit files is in [lib/persistence](../lib/persistence). Export, tethering, and other parts write new
pictures through `NewFile`.

## Edit files

An edit file is one JSON object in compact form. This is what it contains, with most values left out:

```json
{
  "schema": "e4pix.sidecar",
  "version": 2,
  "writer": {},
  "source": { "w": 6000, "h": 4000, "orientation": {}, "decoder": {} },
  "rating": 0,
  "flag": "none",
  "document": {
    "revision": 12,
    "develop": { "exposure": 0.5 },
    "geometry": { "lens": {}, "perspective": {}, "orient": {}, "crop": {} },
    "retouch": { "layers": [] },
    "locals": [],
    "snapshots": {},
    "output": { "sr": { "enabled": false, "scale": 2 } }
  },
  "assets": {}
}
```

- `source` records the size of the decoded photo. All coordinates in the document refer to it. See
  [coordinates.md](coordinates.md#files-recorded-on-a-different-grid) for a photo whose size differs from the record.
- Stroke points are packed as binary (`kPointsFormat`), compressed, and written as base64.
- A snapshot for the history brush contains a full copy of the edits. A stroke that is already in the file is written as
  a reference: its id and its fingerprint.
- `assets` holds mask rasters as PNG. The id is a hash of the pixels, so the same mask is stored once.
- When all assets together exceed `kAssetEmbedLimitBytes`, new ones go to the `.lightkiln.assets` folder. They are PNG
  files with the extension `.mask`. With `.png`, folder watching would import them as photos, and the Android gallery
  would show them.
- A photo without edits, rating, or flag has no edit file. Resetting everything deletes the file.

`DocumentEncoder` and `DocumentDecoder` ([document_codec.dart](../lib/persistence/codec_v2/document_codec.dart)) convert
between the document and JSON. `SidecarV2Codec` ([sidecar_v2.dart](../lib/persistence/codec_v2/sidecar_v2.dart)) adds
the outer object.

### Edit files of e4pix

Up to version 2.x, the app was called e4pix. Edits of `IMG_1.ARW` were in `IMG_1.ARW.e4pix.json`, and large masks in
`IMG_1.ARW.e4pix.assets/`. The names are in [sidecar_names.dart](../lib/persistence/sidecar_names.dart).

- Without an `IMG_1.ARW.lightkiln.json`, the app reads the old file. It never writes to it. The first change goes to a
  new file, and the masks are copied to the new folder.
- With both files, only the new one counts, even if it can't be read.
- After resetting everything, a new file without edits stays next to the old one. Otherwise the old edits would return.
- An old file that can't be read is renamed only when the user discards it.

### Fingerprints

The encoder has a second use. `DocumentFingerprint` hashes the encoded tree of an object, without the keys in
`renderIrrelevant` ([fingerprint.dart](../lib/persistence/codec_v2/fingerprint.dart)). The render cache uses these
hashes as part of its keys. A field that the encoder writes therefore takes part in caching without extra code. See
[caching-and-scheduling.md](caching-and-scheduling.md).

## Data that this version can't read

A file can come from a newer version, or from a copy of the app with more tools. What the app can't read, it keeps:

- An unknown key is stored in the `JsonExtras` of the object it belongs to and written back at the same level.
- An unknown item in a list becomes a placeholder: `UnknownComponent`, `UnknownEffect`, `UnknownRetouchStroke`, or
  `UnknownSnapshot`. It has no effect on the picture and is written back verbatim. The rest of the list works.
- Assets that only a placeholder uses are kept.
- If the structure itself can't be read, or the file has a higher `version`, the app doesn't overwrite it.

## Write an edit file

`SidecarV2Io` ([sidecar_v2_io.dart](../lib/persistence/codec_v2/sidecar_v2_io.dart)) reads and writes in an isolate. It
protects the file in these ways:

- **Changes from outside.** Reading returns a `SidecarFingerprint`, a hash of the bytes. Before it writes, the app reads
  the file again. If the hash differs, another program has changed the file. The result is `SidecarWriteConflict`, and
  nothing is written.
- **Interruptions.** `AtomicFile` ([atomic_file.dart](../lib/persistence/atomic_file.dart)) writes a temporary file in
  the same folder and renames it. A reader sees the old content or the new content. On Windows a rename fails while
  another program has the file open, so it is tried again for a short time.
- **Order.** Assets are written before the JSON that refers to them. Unused assets are deleted after the JSON is in
  place.
- **Unreadable files.** They are never overwritten. When there is something to save, the original is renamed to
  `….corrupt-<time>`, together with its assets folder.
- **Missing files.** A file counts as missing only if its folder exists. A disconnected drive also reports "not found",
  and that must not reset the edits.

`SidecarWriter` ([sidecar_writer.dart](../lib/state/params/sidecar_writer.dart)) decides when to write. It waits for a
short pause in the editing, keeps only the newest version of each photo, and limits how many files are written at the
same time. `SidecarSyncNotifier` loads edit files, tracks a `SidecarStatus` for each photo, and tries again after a
failure. When automatic saving is off, edits stay in memory until you turn it on or save by hand.

## Migration

Older versions are converted when they are read. `SidecarEnvelope`
([sidecar_envelope.dart](../lib/persistence/sidecar_envelope.dart)) finds the version, and `SidecarV2Io` runs the steps
in `sidecarV2Migrations`. Each `SidecarMigration` is a pure function from the JSON of one version to the JSON of the
next.

`V1ToV2` ([v1_to_v2.dart](../lib/persistence/migrations/v1_to_v2.dart)) is the only step so far. Version 1 stored
strokes in the coordinates of the output, and version 2 stores them in [canonical space](coordinates.md). The migration
keeps the place where an edit was *visible*, not the number in the file:

- Points and radii are converted through the geometry of the photo.
- Dodge and burn strokes become a local adjustment with exposure and a luminance range. Sponge strokes become one with
  saturation. The strength is matched at a medium value, so the result looks similar but isn't identical.
- What can't be converted is kept as a placeholder.

Before the first write to a migrated file, the original is copied to `….v1.bak`. An existing backup is never replaced.
Files of e4pix need no backup, because nothing is written to them.

To change the format:

1. Add the field to the model, to the encoder, and to the decoder. Leave it out of the file while it has its default
   value, if the field is optional. Then existing files keep their bytes and their fingerprints.
1. If older versions of the app would misread the file, raise `kSidecarV2Version` and add a step to
   `sidecarV2Migrations`, with tests.
1. Run `test/persistence/` and [architecture_test.dart](../test/architecture_test.dart). The latter checks that each
   encoded field is in the fingerprint or listed as irrelevant.

## Presets and XMP

A preset is an XMP file with the field names that Adobe Camera Raw uses. `XmpExport`
([xmp_export.dart](../lib/services/export/xmp_export.dart)) writes light, color, sharpening, noise reduction, grain
strength, HSL, and the master, red, green, and blue curves. `XmpImport`
([xmp_import.dart](../lib/services/export/xmp_import.dart)) reads the same fields from attributes or child elements.

Limits:

- Only numbers are transferred. The formulas differ from those of Camera Raw, so the same number gives a similar look,
  not the same one.
- Lightroom writes the white balance as absolute values for the camera. The app uses values relative to the decoded
  photo, so it skips them and says so.
- Crop, masks, retouching, lens correction, the luminance curve, and LUTs aren't part of a preset.

`Preset.applyTo` ([preset_state.dart](../lib/state/params/preset_state.dart)) replaces the fields that a preset can
express and leaves the others alone. Exposure, white balance, sharpening, and noise reduction are corrections for one
photo (`PhotoCorrection`). They change only if the preset contains them.

The built-in presets are assets. `AssetsInit` ([assets_init.dart](../lib/services/app/assets_init.dart)) copies them to
the presets folder at the first start and after an update. It records a hash of each file. An update replaces a file
only if its content still matches the record, so your changes and deletions stay.

## LUTs

The library accepts 3D LUTs in the `.cube` format and in the `.vlt` format of Panasonic cameras. Importing parses the
file first and copies it only if it is valid. The parser (`CubeLut`, [cube_lut.dart](../lib/core/lut/cube_lut.dart))
ignores the `DOMAIN_` lines and always uses the range from 0 to 1. 1D LUTs aren't supported.

A document stores the name of a LUT, not its content. If the LUT isn't in the library, the preview shows the photo
without it, and an export fails with an error instead of writing a different look.

## New files

Exports, merged photos, and downloads never replace an existing file. `NewFile`
([new_file.dart](../lib/persistence/new_file.dart)) creates the file in exclusive mode and adds `_1`, `_2`, and so on
until a name is free. Checking first and writing later would leave a gap in which another program can take the name.

## Photo library of iOS

iOS doesn't tell where the photos of its library are, and an edit file has to be next to the photo. So `IosPhotoLibrary`
([ios_photo_library.dart](../lib/state/photos/ios_photo_library.dart)) copies the photos that the user picks into
`Photos/`:

- A photo with a RAW file is copied as that file, also when there is a JPG next to it. Of any other photo, the current
  version with the edits from the Photos app is copied, HEIC as JPG.
- The extended attribute `com.lightkiln.photo` holds the id that the photo has in the library. A photo whose copy is
  still there isn't copied again, so picking it a second time opens its edits. One that was changed in the Photos app
  since then gets a second copy, without the attribute.
- The copies are left out of iCloud backups. Deleting one in the Files app doesn't touch the photo in the library.

## Settings

Settings use the `shared_preferences` plugin. On Windows and Linux that is one JSON file, `shared_preferences.json`, in
the support folder of the app. On Android, macOS, and iOS the system stores them. The file contains the API keys for
[adjustment suggestions](models.md#adjustment-suggestions) as plain text. Remove them before you share it.

- The plugin overwrites the file in place, so an interruption can damage it. `PreferencesFile`
  ([preferences_file.dart](../lib/services/app/preferences_file.dart)) checks the file before the first read and keeps a
  readable copy as `shared_preferences.json.bak`. If the file can't be read, the app restores the copy and tells you.
- After an update, `UpgradeBackup` ([upgrade_backup.dart](../lib/services/app/upgrade_backup.dart)) copies the settings
  and presets to `backups/` in the support folder before anything else changes them.

### Settings and presets of e4pix

At the first start on Windows and Linux, `E4pixData` ([e4pix_data.dart](../lib/services/app/e4pix_data.dart)) copies
settings, presets, LUTs, and watermark pictures from the folders of e4pix 2.x. The old files stay as they are, so both
versions work side by side.

On macOS, Android, and iOS nothing is copied. Export your presets in e4pix and import them again.

## Rules

- Write through `AtomicFile` when a file is replaced, and through `NewFile` when a file is new.
- Don't drop data that you can't read. Keep it and write it back.
- Don't show "saved" before the write has returned.
- Keep file access out of the main isolate for anything larger than a few settings.
- Don't change the hash in `fingerprint.dart`. Snapshots store fingerprints, so this changes the file format.
