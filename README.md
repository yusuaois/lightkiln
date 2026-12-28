<div align="center">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/logo_dark.svg">
  <img src="docs/logo.svg" alt="Lightkiln Logo" width="350">
</picture>

# Lightkiln

**Open-source RAW photo editor and tethering app for Windows, Android, macOS, Linux, and iOS**

[![Release](https://img.shields.io/github/v/release/yusuaois/lightkiln)](https://github.com/yusuaois/lightkiln/releases/latest)
[![License](https://img.shields.io/badge/license-GPL--3.0-blue)](LICENSE)

[简体中文](README.zh-CN.md) | English

<img src="docs/screenshot_main.png" alt="Lightkiln Screenshot" width="700"/>

</div>

## Download

Get the latest version from [Releases](https://github.com/yusuaois/lightkiln/releases/latest):

| Platform | Requirements | Package | Status |
|----------|--------------|---------|--------|
| Windows | Windows 10 / 11 | `Setup.exe`, `Portable.zip` (no installation) | ✅ Primary target |
| Android | Android 7.0+ | `arm64-v8a`, `armeabi-v7a`, `universal` | ✅ Supported |
| Linux | Ubuntu 24.04 / Debian 13 / Fedora 39+ | `AppImage`, `deb`, `tar.gz` | ✅ Built, lightly tested |
| macOS | macOS 14+ | `dmg` | 🧪 Beta |
| iOS / iPadOS | 15.1+ | `ipa` (unsigned, needs your own signature) | 🧪 Beta |

- Linux requires `xdg-desktop-portal` for file dialogs
- Linux and macOS require `gphoto2` for USB tethering; iOS has no USB tethering

## Features

- **Color**: Exposure, white balance, HSL, RGB curves, LUTs, denoise, sharpening, film grain
- **Local adjustments**: Brush, gradients, luminance range, color range, auto mask, AI subject selection
- **Retouching**: Clone stamp, healing brush, spot heal, dodge & burn, sponge, history brush
- **Geometry**: Lens correction, perspective correction, crop, straighten, rotate, flip
- **HDR merge**: RAW to editable DNG, exposure fusion for other formats
- **Tethered shooting**: USB connection, watched folders
- **Export**: Batch export, background queue, filename templates, 2× super resolution, watermark borders
- **Presets**: 22 built-in presets, Lightroom `.xmp` import and export
- **AI suggestions**: Claude / GPT / DeepSeek and more, with your own API key; a downscaled copy of the photo is sent to the selected provider
- **Non-destructive editing**: Originals stay unchanged, edits saved in `.lightkiln.json` files, 100 undo steps

See the [full feature list](docs/features.md).

## Supported Formats & Cameras

- **RAW**: ARW, CR2, CR3, NEF, RAF, DNG, ORF, RW2, and more
- **Common images**: JPEG, PNG, TIFF, WebP, BMP
- **Tethering**: Panasonic, <ins>Canon, Nikon, Sony, Fujifilm</ins> (underlined: untested)

See [supported formats and cameras](docs/supported-cameras.md) for models and format limits.

## Development & Feedback

- **Build**: [docs/development.md](docs/development.md)
- **Architecture**: [docs/architecture.md](docs/architecture.md)
- **All developer docs**: [docs/](docs/README.md)
- **Contributing**: [CONTRIBUTING.md](CONTRIBUTING.md)
- **Report a problem**: [Issues](https://github.com/yusuaois/lightkiln/issues), or **Settings → About → Report a Problem** in the app

## License

[GPL v3](LICENSE). Third-party components, models, the lens database, and film presets have their own licenses, listed in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md). The EdgeSAM model is for non-commercial use only.
