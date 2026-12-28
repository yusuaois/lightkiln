# 新手引导

简体中文 | [English](tour.md)

首次打开应用时显示：先是欢迎卡，再逐个介绍主页面的按钮。引导直接盖在真实界面上，没有截图要更新；圈会自动对准按钮。

步骤都在 [tour_steps.dart](../lib/widgets/tour/tour_steps.dart) 里，一行一步：

```dart
TourStep(Icons.compare, 'tourCompare', 'tourCompareText'),
```

依次是按钮的图标、标题、说明。标题和说明写的是键名，文字在 [zh-CN.json](../assets/translations/zh-CN.json) 和
[en-US.json](../assets/translations/en-US.json) 里。不以 `tour` 开头的键名（例如 `export`）是按钮本来的名称，改了以后应用里其他地方也会变。

| 要改什么 | 怎么改 |
|---|---|
| 改文字 | 在两个翻译文件里改 |
| 删一步 | 删掉那一行 |
| 换顺序 | 调换行的位置 |
| 加一步 | 复制一行，换成新按钮的图标和两个新键名，再在两个翻译文件里加上这两个键 |
| 按钮换了图标 | 把那一行的图标换成新的 |
| 按钮换了位置 | 不用改 |
| 圈住整排可滑动的按钮 | 加上 `wholeRow: true` |
| iOS 不能连接相机，要换一句文字 | 加上 `textWithoutCamera:` 和键名 |
| 换示例照片 | 替换 [sample.jpg](../assets/tour/sample.jpg) |
| 改欢迎卡、权限 | [tour.dart](../lib/widgets/tour/tour.dart) 里的 `_TourState` 和 `_Permissions` |
| 让所有人再看一次 | 给 [app_settings_state.dart](../lib/state/app_settings_state.dart) 里的 `tour_seen` 换个名字 |

按钮的图标这样找：在翻译文件里搜按钮的名称，得到键名，再在 `lib/widgets` 里搜它，例如 `tr('crop')`，图标就写在旁边。

- 按钮要在主页面上看得到，不能在菜单、对话框或设置里。
- 同一个图标出现两次时，圈住第一个。
- 屏幕上没有的按钮会自动跳过，所以只在某种布局或某个平台上才有的按钮也可以写进来。

## 检查

在「设置 › 关于 › 新手引导」里可以重看。下面的测试会在三种布局里走一遍，找不到按钮或缺文字的步骤会列出名字：

```bash
fvm flutter test test/widgets/tour_test.dart
```
