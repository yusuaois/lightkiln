# Features

[简体中文](features.zh-CN.md) | English

## Color

- **Basic adjustments**: Exposure, contrast, highlights, shadows, whites, blacks
- **White balance and color**: Temperature, tint, saturation, vibrance
- **HSL**: 8 bands (red, orange, yellow, green, aqua, blue, purple, magenta), each with hue, saturation, and luminance
- **RGB curves**: Master curve, plus separate red, green, blue, and luminance curves
- **LUTs**: `.cube` and `.vlt` files, two slots (A and B) in series, saved for each photo
- **Denoise**: Separate luminance and color controls
- **Sharpening**: Amount, radius, masking threshold
- **Film grain**: Amount, size, shadow and highlight thresholds and strengths, red and blue channel strengths, channel
  correlation, color preservation

## Local adjustments

- **Masks**: Brush, linear gradient, radial gradient, luminance range, color range; add, subtract, intersect
- **Brush**: Size, hardness, flow; paint or erase
- **Auto Mask**: Paints only areas with a color similar to the one under the brush tip
- **Subject selection**: Tap a subject to select it, then add or exclude areas
- **Smart region**: Selects connected areas of similar color
- **Stroke editing**: Change the size, hardness, or flow of a painted stroke, or delete it
- **Number of adjustments**: Unlimited

## Retouching

- **Clone Stamp**: Manual sampling, with a source that follows the brush
- **Healing Brush**: Keeps the sampled texture and matches the color and brightness around the target
- **Spot Heal**: Automatic sampling
- **Dodge & Burn**: Exposure for shadows, midtones, or highlights, adjustable after painting
- **Sponge**: Raises or lowers saturation, adjustable after painting
- **History Brush**: Restores retouching from a history state; **Restore from History** also restores color and local
  adjustments
- **Pressure and smoothing**: Pen pressure, stroke smoothing, and a stylus mode that disables finger drawing

## Geometry

- **Lens correction**: Distortion, chromatic aberration, vignetting; based on the [Lensfun](https://lensfun.github.io)
  database
- **Perspective correction**: Horizontal, vertical
- **Crop**: Free or fixed aspect ratio
- **Transform**: Rotate, flip, straighten

## HDR merge

- **RAW merge**: Editable DNG, with ghost removal and auto settings
- **Exposure fusion**: Two or more photos with different exposures, aligned automatically, saved as JPEG or PNG

## Tethered shooting

- **USB connection**: No extra software on Windows and Android; `gphoto2` required on macOS and Linux; not on iOS. See
  [supported cameras](supported-cameras.md#tethering)
- **Watched folders**: Imports new photos from a folder, including folders synced by Dropbox, Syncthing, and similar
  programs
- **Import mode**: RAW priority, RAW only, all

## Export

- **Batch export**: Background queue, cancel at any time, edit while exporting
- **Filename templates**: `{name}`, `{seq}`, `{date}`, `{camera}`, `{iso}`, and more
- **Super Resolution**: 2× AI upscaling, runs on the device
- **Save to Photos**: Into the photo library or a folder (iOS)

### Watermark border

- **Background**: Solid color, blurred original, custom image
- **Logo**: 13 built-in brands (light and dark), custom image
- **EXIF**: Camera, lens, and settings read from the photo, or custom text
- **Layout**: Above, below, or in a corner of the photo; canvas ratio auto, 1:1, 4:3, 16:9, and more
- **Style**: Rounded corners, shadow, border width, font, font weight

## Photo management

- **Photo picker (Android, iOS)**: Albums or a folder, selection by day. Android opens the original files, iOS copies the
  photos of the library into the app
- **Non-destructive editing**: Edits saved next to the photo in `.lightkiln.json` files, large selections in a
  `.lightkiln.assets` folder; both can move to another device with the photo
- **Earlier edits**: Reads `.e4pix.json` files from e4pix 2.x and leaves them unchanged; new edits are saved in
  `.lightkiln.json` files
- **History**: 100 undo steps
- **Sync adjustments**: Applies settings to several photos
- **Filters**: Ratings, flags
- **Presets**: 22 built-in presets, custom presets, Lightroom `.xmp` import and export

## View

- **Histogram**: Live RGB histogram, draggable
- **Color picker**: RGB and HEX values; a click copies the HEX value
- **Before and after**: Split view, or hold `\` to show the original

## AI suggestions

- **Providers**: Claude, GPT, Gemini, DeepSeek, Qwen, Kimi, Zhipu GLM, OpenRouter, custom endpoint
- **Models**: Current list from the provider, or any model name
- **Setup**: **Settings → AI Service Configuration**; the API key is stored only on the device
- **Privacy**: A downscaled copy of the photo is sent to the selected provider

## App

- **Theme**: Material You, with the wallpaper or accent color of the system, or a custom color (iOS: custom color only)
- **Icon style**: Seven colors (Windows, Android, iOS)
- **Shortcuts**: Customizable
- **Languages**: English, Simplified Chinese
- **In-app updates**: Windows, Android, Linux (AppImage)
- **Problem reports**: Submitted on GitHub, with an optional log
