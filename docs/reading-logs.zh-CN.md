# 怎么看日志

简体中文 | [English](reading-logs.md)

收到别人发来的日志后，怎样找到问题的原因。

## 拿到日志

1. 打开「设置 › 调试 › 调试模式」。没打开时，日志只有这一次运行的内容，闪退后就没有了。
1. 重现一次问题。
1. 在「设置 › 关于 › 反馈问题」里保存日志，内容是最近一周的。

「设置 › 调试 › 查看日志 › 导出日志」存下的内容相同，还包括更早的。两种文件都已去除个人信息：

| 日志里 | 原来是 |
|---|---|
| `<file 1>.nef` | 照片、LUT、预设的文件名。编号相同就是同一个名字 |
| `<path 2>` | 文件夹。`non-ASCII` 表示路径里有中文等英文以外的字符 |
| `<user>`、`<address>`、`<key>`、`<removed>` | 用户名或电脑名；自定义的 AI 地址；密钥；序列号、机主、位置、邮箱 |

「文档」里 `Lightkiln` 文件夹中的 `debug_log.txt` 是原始文件，名字都在里面，不要让人公开发出来。

## 阅读顺序

日志开头是保存日志时的状态：版本、系统、显卡、内存、改过的设置、当时打开的照片和它的编辑。后面每件事一条，格式为
`[时间] [标签] 内容`。没有时间的行属于上面那一条。

1. 找到出问题的时间，或者搜索 `failed`、`cannot`、`error`、`exception`、`damaged`。
1. 从那里往上看用户做了什么：`open`、`started`、`take a photo`。
1. 有堆栈时，找第一个 `package:lightkiln/`，后面是那个版本源码里的文件和行号。

耗时较长的任务会写明停在哪一步、每一步用了多久、系统给出的原因：

```text
[Export] "<file 1>.nef" started: png, exposure 0.50, curves, 749 MB used, 14755 MB free
[Export] "<file 1>.nef" still in render after 10.0 s, 3 of 8 blocks, 812 MB used, 14559 MB free
[Export] "<file 1>.nef" failed in write, 6064x4040, 41.3 MB after 6.0 s (decode 2376 ms, …): … No space left on device
```

只有开始、没有结束，说明任务还在运行，或者随应用一起中断了。`[Log] left out 620 repeats of: …` 表示同一条在十秒内超过五次，其余省略。

## 按问题查找

| 问题 | 搜索 | 能看出什么 |
|---|---|---|
| 照片打不开 | `cannot decode` | 错误、文件大小、[开头几个字节](#开头几个字节)；RAW 还有机型、格式、压缩方式、尺寸 |
| 花纹、颜色不对 | `decoded "` | `damaged data`：文件已损坏。`no color matrix`：解码器没有这台相机的颜色数据。高光发粉，且 `brightest` 与 `white` 不同：白电平不对 |
| 画面全黑或全白 | `the whole picture is` | 由列出的编辑造成，或者照片本身就是这样。直方图开着却没有这一条，说明画面算对了，问题在显卡驱动或屏幕 |
| 调整后没有变化 | `[ViewportRender]`、`Render failed` | 错误、编辑、堆栈 |
| 导出失败或卡住 | `[Export]` | 停在哪一步、错误、内存 |
| 联机拍摄 | `[Camera]`、`[Tether]` | 搜索、连接、每一张照片、[相机](#相机)拒绝了什么 |
| 闪退 | `did not close`、`[Exit]`、`[Logcat]`、`[Uncaught]` | 见[闪退](#闪退) |
| 内存不够 | `low on memory`、`Out of memory`、`MB used` | 当时的内存，和正在进行的任务 |
| 变卡、没有响应 | `[Frames]`、`is shown after`、`was finished` | 见[卡顿](#卡顿)。后两个是照片、最终画面多久才出现 |
| 编辑丢失 | `[Sidecar]` | 每张照片读到什么、存了什么、为什么没存上 |
| AI 调色建议 | `[AI]` | 服务商、模型、HTTP 状态、对方返回的原因 |
| 更新 | `[Update]` | 下载、安装，以及安装程序日志的末尾 |
| 合成 HDR | `[HDR]`、`[RawMerge]` | 照片、对齐、停在哪一步、错误 |
| 主体、智能选区 | `[Segmentation]`、`[SmartRegion]` | 停在哪一步、为什么没选中 |
| 镜头校正 | `[LensfunDB]` | 照片的相机和镜头，数据库里有没有 |
| 压感 | `[Pen]` | 第一笔的压力，和笔能报告的范围 |
| 预设、LUT | `[Presets]`、`[LutLibrary]`、`[LutTextureCache]` | 哪个文件读不出来、为什么；LUT 是否已安装 |
| 列表里缺照片 | `[Import]`、`left out`、`[Permission]` | 缺几张、为什么；Android 是否允许读取文件 |
| 界面局部变灰、按钮没反应 | `[FlutterError]`、`[Uncaught]` | 错误、涉及的控件或文件、代码位置 |
| 布局或标题栏不对 | `[Window]` | 窗口大小、方向、显示着哪些系统栏、标题栏是否由应用绘制 |

仍然看不出来时，再要截图、原照片，以及照片旁边的 `….lightkiln.json`（编辑都在里面）。

## 开头几个字节

| 字节 | 文件 |
|---|---|
| `FF D8 FF` | JPEG |
| `49 49 2A 00`、`4D 4D 00 2A` | TIFF、DNG 和多数 RAW |
| `49 49 55 00`、`49 49 52`、`46 55 4A 49` | RW2、ORF、RAF |
| `?? ?? ?? ?? 66 74 79 70` | 后面是 `63 72 78` 为 CR3，否则为 HEIC、AVIF 或视频 |
| `89 50 4E 47` | PNG |
| `3C` | 网页，下载时误存成照片 |
| `50 4B 03 04` | ZIP |
| `00 00 00 00` | 多为复制中断 |
| `nothing` | 空文件 |

`Input/output error` 多为文件末尾缺失。

## 相机

`refused command 9404 (…): PTP Device Busy 2019` 是相机对一条命令的答复：`2019` 忙，`2005` 不支持，`200f` 不允许，`2002`
一般错误（松下忙的时候也这样答）。`Could not claim the USB device (-53)` 表示相机正被其他程序占用。

搜索结果里的 `not supported: 05ac:12a8` 是没认出来的 USB 设备，前一个编号是厂商：`04a9` 佳能、`04b0` 尼康、`04cb` 富士、`04da`
松下、`054c` 索尼。

## 卡顿

`[Frames]` 写明最慢的一帧把时间花在哪里：

| 部分 | 时间花在 |
|---|---|
| `wait` | 主线程上的其他工作 |
| `build` | 构建界面 |
| `queue` | 显卡渲染照片 |
| `raster` | 绘制界面 |

## 闪退

闪退当时不会留下记录。下次启动时写入 `the last run did not close`，它上面的几条就是最后发生的事，例如 `open "<file 3>.dng"`。

Android、Windows 和 iOS 会自己记录闪退，反馈里以 `[Exit]` 附上：

- Android：信号 11、7 是内存访问错误，6 是主动中止；`low memory` 是被系统关闭。
- Windows：`c0000005` 是内存访问错误，`c0000409` 是主动中止，`c00000fd` 是栈溢出，`e06d7363` 是没有处理的 C++ 异常。
- iOS：只有在库里的位置，没有函数名；下次启动时系统才交出记录；内存不足不会记录。
- 库的名字说明出在哪一部分：`lightkiln_raw` 是 RAW 解码，`flutter` 是引擎；`vulkan`、`libGLES`、`nvwgf2umx.dll`、`atidxx64.dll`、
  `amdxx64.dll`、`igd10….dll` 是显卡驱动。

其他系统需另外索取：macOS 为 `~/Library/Logs/DiagnosticReports` 里的 `Lightkiln-….ips`，Linux 为 `coredumpctl info lightkiln` 的输出。

Windows 上打不开应用时，索取「事件查看器 › Windows 日志 › 应用程序」里来源为 `Application Error` 的一条，内容与 `[Exit]` 相同。
更新后才打不开的，再要安装程序的日志：`%LOCALAPPDATA%\yusuaois\Lightkiln\update_install.log`；手动运行安装程序的为
`%TEMP%` 里的 `Setup Log ….txt`。

## 新增一条日志

- 写 `debugPrint('[标签] …')`，用英文。文件名用 `logName(path)`，错误用 `describeError(error, stack)`，耗时较长的任务用
  `TaskLog`，都在 [lib/services/debug](../lib/services/debug) 里。
- 含有 `failed`、`cannot`、`error`、`exception`、`could not`、`damaged` 的条目会标为错误，正常情况不要用这些词。
- 不要每一帧、每个笔画点都记一条，应像 `SlowFrames` 那样汇总。
- 在 [log_redactor_test.dart](../test/services/log_redactor_test.dart) 里加上这一条，它检查名字已去除、其余内容不变。
