<div align="center">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/logo_dark.svg">
  <img src="docs/logo.svg" alt="Lightkiln Logo" width="350">
</picture>

# Lightkiln

**开源的 RAW 照片编辑与联机拍摄软件，支持 Windows、Android、macOS、Linux 和 iOS**

[![Release](https://img.shields.io/github/v/release/yusuaois/lightkiln)](https://github.com/yusuaois/lightkiln/releases/latest)
[![License](https://img.shields.io/badge/license-GPL--3.0-blue)](LICENSE)

简体中文 | [English](README.md)

<img src="docs/screenshot_main.zh-CN.png" alt="Lightkiln Screenshot" width="700"/>

</div>

## 下载与安装

从 [Releases](https://github.com/yusuaois/lightkiln/releases/latest) 下载：

| 平台 | 系统要求 | 安装包 | 状态 |
|------|------|------|------|
| Windows | Windows 10 / 11 | `Setup.exe`、`Portable.zip`（免安装） | ✅ 主力开发平台 |
| Android | Android 7.0+ | `arm64-v8a`、`armeabi-v7a`、`universal` | ✅ 已适配 |
| Linux | Ubuntu 24.04 / Debian 13 / Fedora 39+ | `AppImage`、`deb`、`tar.gz` | ✅ 构建，少量测试 |
| macOS | macOS 14+ | `dmg` | 🧪 测试版 |
| iOS / iPadOS | 15.1+ | `ipa`（未签名，需自行签名） | 🧪 测试版 |

- Linux 选择文件需安装 `xdg-desktop-portal`
- Linux / macOS 使用 USB 联机需安装 `gphoto2`，iOS 不支持 USB 联机

## 功能

- **调色**：曝光、白平衡、HSL、RGB 曲线、LUT、降噪、锐化、胶片颗粒
- **局部调整**：画笔、渐变、明亮度范围、颜色范围、自动蒙版、AI 主体选择
- **修饰**：仿制图章、修复画笔、污点修复、加深减淡、海绵、历史记录画笔
- **几何**：镜头校正、透视校正、裁剪、拉直、旋转、翻转
- **HDR 合成**：RAW 合成为可编辑的 DNG，其他格式曝光合成
- **联机拍摄**：USB 直连、文件夹监控
- **导出**：批量导出、后台队列、文件名模板、2× 超分辨率、水印边框
- **预设**：22 个内置预设，导入 / 导出 Lightroom `.xmp`
- **AI 调色建议**：支持 Claude / GPT / DeepSeek 等，需自备 API Key，照片缩小后发送至所选服务商
- **非破坏性编辑**：不修改原图，编辑保存至 `.lightkiln.json` 文件，100 步撤销 / 重做

完整列表见 [功能列表](docs/features.zh-CN.md)。

## 支持的格式与机型

- **RAW**：ARW、CR2、CR3、NEF、RAF、DNG、ORF、RW2 等
- **常规图片**：JPEG、PNG、TIFF、WebP、BMP
- **联机机型**：松下、<ins>佳能、尼康、索尼、富士</ins>（下划线表示未经实测）

具体型号与格式限制见 [支持的格式与机型](docs/supported-cameras.zh-CN.md)。

## 开发与反馈

- **编译**：[docs/development.md](docs/development.md)
- **架构**：[docs/architecture.md](docs/architecture.md)
- **全部开发文档**：[docs/](docs/README.md)（英文）
- **参与贡献**：[CONTRIBUTING.md](CONTRIBUTING.md)（英文）
- **反馈问题**：[Issues](https://github.com/yusuaois/lightkiln/issues)，或应用内「设置 → 关于 → 反馈问题」

## 许可证

[GPL v3](LICENSE)。第三方组件、模型、镜头库和胶片预设的许可证见 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)，其中 EdgeSAM 模型限非商用。
