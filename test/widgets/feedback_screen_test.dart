// The page to report a problem: what is seen, copied, filled in on GitHub and saved is the same
// text, and an unfinished report is not lost.
import 'dart:convert';
import 'dart:io';

import 'package:e4pix/core/theme/app_theme.dart';
import 'package:e4pix/screens/feedback_screen.dart';
import 'package:e4pix/services/debug/debug_log_service.dart';
import 'package:e4pix/services/feedback/feedback_log.dart';
import 'package:e4pix/services/feedback/feedback_report.dart';
import 'package:e4pix/state/providers.dart';
import 'package:e4pix/widgets/settings/about_tiles.dart';
import 'package:file_picker/file_picker.dart';
// ignore: implementation_imports
import 'package:file_picker/src/platform/file_picker_platform_interface.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../helpers/translations.dart';

class _Picker extends FilePickerPlatform {
  /// The location chosen by the user, or null for cancel.
  String? answer;
  Object? error;
  final saved = <(String, String)>[];

  @override
  Future<String?> saveFile({
    String? dialogTitle,
    required String fileName,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    required Uint8List bytes,
    Function(FilePickerStatus)? onFileLoading,
    bool lockParentWindow = false,
  }) async {
    if (error case final error?) throw error;
    saved.add((fileName, utf8.decode(bytes)));
    return answer;
  }
}

class _Paths extends PathProviderPlatform {
  final String root;
  _Paths(this.root);

  @override
  Future<String?> getDownloadsPath() async => p.join(root, 'Downloads');

  @override
  Future<String?> getApplicationDocumentsPath() async => p.join(root, 'Documents');
}

void main() {
  final log = DebugLogService.instance;
  late ProviderContainer container;
  late Directory dir;
  late _Picker picker;

  /// The addresses passed to the browser (and to the folder window). [browser] decides whether they
  /// open.
  late List<String> opened;
  late bool Function() browser;
  String? clipboard;

  final whatField = find.descendant(of: find.byKey(const ValueKey('feedbackWhat')), matching: find.byType(TextField));
  final infoField = find.descendant(of: find.byKey(const ValueKey('feedbackInfo')), matching: find.byType(TextField));

  setUp(() async {
    loadTranslations('zh-CN');
    SharedPreferences.setMockInitialValues({});
    dir = Directory.systemTemp.createTempSync('e4pix_feedback_');
    Directory(p.join(dir.path, 'Downloads')).createSync();
    Directory(p.join(dir.path, 'Documents')).createSync();
    addTearDown(() => dir.deleteSync(recursive: true));
    opened = [];
    browser = () => true;
    clipboard = null;

    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    void mock(MethodChannel channel, Object? Function(MethodCall call) answer) {
      messenger.setMockMethodCallHandler(channel, (call) async => answer(call));
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    }

    mock(const MethodChannel('plugins.flutter.io/url_launcher'), (call) {
      opened.add((call.arguments as Map)['url'] as String);
      return browser();
    });
    mock(SystemChannels.platform, (call) {
      if (call.method == 'Clipboard.setData') clipboard = (call.arguments as Map)['text'] as String;
      return null;
    });
    mock(
      const MethodChannel('dev.fluttercommunity.plus/package_info'),
      (_) => {'appName': 'e4pix', 'packageName': 'e4pix', 'version': '3.0.0', 'buildNumber': '99'},
    );

    final before = FilePickerPlatform.instance;
    FilePickerPlatform.instance = picker = _Picker();
    addTearDown(() => FilePickerPlatform.instance = before);
    final paths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _Paths(dir.path);
    addTearDown(() => PathProviderPlatform.instance = paths);

    log.enabled = false;
    await log.clear();
    log.add(r'[ImageLoader] decoded C:\Users\Bob\Pictures\DSC1.ARW');
    addTearDown(() => log.enabled = false);

    container = ProviderContainer();
    addTearDown(container.dispose);
  });

  /// Real file access and another isolate need real time.
  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 12; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> open(WidgetTester tester, {Size size = const Size(800, 1600), double scale = 1}) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: appTheme(customColorScheme(0xFF888888)),
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(scale)),
            child: child!,
          ),
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () =>
                    Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => const FeedbackScreen())),
                child: const Text('打开那一页'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开那一页'));
    await settle(tester);
    expect(find.byType(FeedbackScreen), findsOneWidget);
  }

  Future<void> press(WidgetTester tester, String label) async {
    await tester.ensureVisible(find.text(label));
    await tester.tap(find.text(label));
    await settle(tester);
  }

  String textIn(WidgetTester tester, Finder field) => tester.widget<TextField>(field).controller!.text;

  Uri issue() => Uri.parse(opened.single);

  const windows = TargetPlatformVariant({TargetPlatform.windows});
  const linux = TargetPlatformVariant({TargetPlatform.linux});
  const android = TargetPlatformVariant({TargetPlatform.android});

  testWidgets('打开 GitHub：标题是第一行，正文是两个框里的字，也复制了一份', (tester) async {
    await open(tester);
    expect(textIn(tester, infoField), startsWith('e4pix 3.0.0 (99)\n'));
    await tester.enterText(whatField, '导出以后是黑的\n选了 TIFF');
    await tester.enterText(infoField, 'e4pix 3.0.0');
    await press(tester, '打开');

    expect(issue().path, '/yusuaois/e4pix/issues/new');
    expect(issue().queryParameters, {'title': '导出以后是黑的', 'body': '导出以后是黑的\n选了 TIFF\n\ne4pix 3.0.0'});
    expect(clipboard, issue().queryParameters['body']);
    expect(find.text('内容已复制，如页面为空请粘贴'), findsOneWidget);
  }, variant: windows);

  testWidgets('什么都没写：说先写一句，不打开', (tester) async {
    await open(tester);
    await press(tester, '打开');
    expect(opened, isEmpty);
    expect(find.text('请填写问题描述'), findsOneWidget);
    await tester.enterText(whatField, 'x');
    await tester.pump();
    expect(find.text('请填写问题描述'), findsNothing);
  });

  testWidgets('太长：网页里请他粘贴，全文在剪贴板里', (tester) async {
    await open(tester);
    final long = '很长的一段。' * 400;
    await tester.enterText(whatField, long);
    await press(tester, '打开');
    expect(issue().queryParameters['body'], '内容已复制到剪贴板，请粘贴到此处');
    expect(clipboard, startsWith('$long\n\ne4pix 3.0.0'));
    expect(find.text('内容过长，已复制到剪贴板，请粘贴到正文框'), findsOneWidget);
  }, variant: windows);

  testWidgets('浏览器打不开：写着地址，留在那里；下一次打开了就收起', (tester) async {
    await open(tester);
    await tester.enterText(whatField, '打不开照片');
    final message = find.text('无法打开浏览器，内容已复制。请手动访问 ${FeedbackReport.issuesDisplay}');
    for (final fail in [() => false, () => throw PlatformException(code: 'open_error')]) {
      browser = fail;
      await press(tester, '打开');
      expect(message, findsOneWidget);
      expect(clipboard, startsWith('打不开照片'));
    }
    browser = () => true;
    await press(tester, '打开');
    expect(message, findsNothing);
  });

  testWidgets('写到一半离开：下次打开、下次启动都还在', (tester) async {
    await open(tester);
    await tester.enterText(whatField, '写到一半');
    await tester.pageBack();
    await settle(tester);
    expect(find.byType(FeedbackScreen), findsNothing);
    expect(container.read(feedbackDraftProvider), '写到一半');
    expect((await SharedPreferences.getInstance()).getString('feedback_draft'), '写到一半');
    await tester.tap(find.text('打开那一页'));
    await settle(tester);
    expect(textIn(tester, whatField), '写到一半');
  });

  testWidgets('应用转到后台：马上存', (tester) async {
    await open(tester);
    await tester.enterText(whatField, '写到一半');
    expect(container.read(feedbackDraftProvider), '');
    for (final state in [AppLifecycleState.inactive, AppLifecycleState.hidden]) {
      tester.binding.handleAppLifecycleStateChanged(state);
    }
    expect(container.read(feedbackDraftProvider), '写到一半');
    for (final state in [AppLifecycleState.inactive, AppLifecycleState.resumed]) {
      tester.binding.handleAppLifecycleStateChanged(state);
    }
  });

  testWidgets('清空：写了才有，能撤销', (tester) async {
    await open(tester);
    expect(find.text('清空'), findsNothing);
    await tester.enterText(whatField, '写错了');
    await tester.pump();
    await press(tester, '清空');
    expect(textIn(tester, whatField), '');
    expect(container.read(feedbackDraftProvider), '');
    expect(find.text('清空'), findsNothing);
    await press(tester, '撤销');
    await tester.pump(const Duration(seconds: 1));
    expect(textIn(tester, whatField), '写错了');
    expect(container.read(feedbackDraftProvider), '写错了');
  });

  testWidgets('清空之后离开这一页，提示还在：撤销照样把字放回去', (tester) async {
    await open(tester);
    await tester.enterText(whatField, '写错了');
    await tester.pump();
    await press(tester, '清空');
    await tester.pageBack();
    await settle(tester);
    expect(find.byType(FeedbackScreen), findsNothing);
    await tester.tap(find.text('撤销'));
    await settle(tester);
    expect(container.read(feedbackDraftProvider), '写错了');
    await tester.tap(find.text('打开那一页'));
    await settle(tester);
    expect(textIn(tester, whatField), '写错了');
  });

  testWidgets('不附日志：存日志那一步没有了，后面的往前编号', (tester) async {
    await open(tester);
    List<String> steps() => [
      for (final e in find.textContaining(RegExp(r'^[1-9]$')).evaluate()) (e.widget as Text).data!,
    ];
    expect(steps(), ['1', '2', '3']);
    expect(find.text('将日志和截图拖入正文框，然后点击绿色的 Create 按钮'), findsOneWidget);
    await press(tester, '附带日志');
    expect(steps(), ['1', '2']);
    for (final gone in ['保存日志', '保存', '查看日志内容', '调试模式']) {
      expect(find.text(gone), findsNothing, reason: gone);
    }
    expect(find.text('可将截图拖入正文框，然后点击绿色的 Create 按钮'), findsOneWidget);
  }, variant: windows);

  testWidgets('存日志：进「下载」，和看到的一字不差；再存一次不盖掉前一个', (tester) async {
    await open(tester);
    await tester.enterText(whatField, '闪退');
    await tester.enterText(infoField, 'e4pix 3.0.0');
    await press(tester, '查看日志内容');
    final seen = tester.widget<FeedbackLogScreen>(find.byType(FeedbackLogScreen)).text;
    expect(seen, startsWith('闪退\n\ne4pix 3.0.0\n\n['));
    expect(seen, contains('[ImageLoader] decoded <file 1>.arw'));
    expect(seen, isNot(contains('Bob')));
    expect(find.textContaining('decoded <file 1>.arw'), findsOneWidget);
    await tester.pageBack();
    await settle(tester);

    await press(tester, '保存');
    await press(tester, '保存');
    final downloads = Directory(p.join(dir.path, 'Downloads'));
    final files = downloads.listSync().whereType<File>().toList();
    expect(files, hasLength(2));
    for (final file in files) {
      expect(p.basename(file.path), matches(r'^e4pix-log-\d{8}-\d{4}(_1)?\.txt$'));
      expect(file.readAsStringSync(), seen);
    }
    expect(find.textContaining('已保存：${downloads.path}'), findsOneWidget);
    // Opens that folder.
    expect(opened, everyElement(Uri.directory(downloads.path).toString()));
    expect(opened, hasLength(2));
  }, variant: linux);

  testWidgets('电脑上都存进「下载」，再指给用户看', (tester) async {
    String? shown;
    final path = await tester.runAsync(() => saveFeedbackLog('x', reveal: (path) async => shown = path));
    expect(p.dirname(path!), p.join(dir.path, 'Downloads'));
    expect(File(path).readAsStringSync(), 'x');
    expect(shown, path);
    expect(picker.saved, isEmpty);
  }, variant: TargetPlatformVariant.desktop());

  testWidgets('「下载」写不了：存到文档里，写着在哪里', (tester) async {
    Directory(p.join(dir.path, 'Downloads')).deleteSync();
    await open(tester);
    await press(tester, '保存');
    final documents = Directory(p.join(dir.path, 'Documents'));
    expect(documents.listSync(), hasLength(1));
    expect(find.textContaining('已保存：${documents.path}'), findsOneWidget);
  }, variant: linux);

  testWidgets('手机上：用系统的保存框；取消时什么都不说，出错时说', (tester) async {
    await open(tester);
    await press(tester, '保存');
    expect(picker.saved.single.$1, matches(r'^e4pix-log-\d{8}-\d{4}\.txt$'));
    expect(picker.saved.single.$2, contains('decoded <file 1>.arw'));
    expect(find.textContaining('已保存'), findsNothing);
    picker.answer = '/storage/emulated/0/Download/e4pix-log.txt';
    await press(tester, '保存');
    expect(find.text('已保存：e4pix-log.txt'), findsOneWidget);
    picker.error = 'full';
    await press(tester, '保存');
    expect(find.text('保存失败：full'), findsOneWidget);
    expect(find.textContaining('已保存'), findsNothing);
    expect(find.text('点击正文框下方的回形针图标添加日志和截图，然后点击绿色的 Create 按钮'), findsOneWidget);
  }, variant: android);

  testWidgets('调试日志关着：有那个开关，打开之后还在；本来就开着：没有', (tester) async {
    await open(tester);
    await press(tester, '调试模式');
    expect(log.enabled, isTrue);
    expect(find.text('调试模式'), findsOneWidget);
    await tester.pageBack();
    await settle(tester);
    await tester.tap(find.text('打开那一页'));
    await settle(tester);
    expect(find.text('附带日志'), findsOneWidget);
    expect(find.text('调试模式'), findsNothing);
  });

  testWidgets('「关于」里有一行，点它打开', (tester) async {
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(
          home: Scaffold(body: SingleChildScrollView(child: AboutTiles())),
        ),
      ),
    );
    await settle(tester);
    await press(tester, '反馈问题');
    expect(find.byType(FeedbackScreen), findsOneWidget);
  });

  for (final lang in ['zh-CN', 'en-US']) {
    for (final size in const [Size(320, 640), Size(412, 915), Size(915, 412), Size(1400, 900)]) {
      for (final scale in [1.0, 2.0]) {
        testWidgets('$lang ${size.width.toInt()} 宽，字 $scale 倍：不溢出', (tester) async {
          loadTranslations(lang);
          browser = () => false;
          await open(tester, size: size, scale: scale);
          await tester.enterText(whatField, 'x ' * 200);
          await tester.pump();
          final list = find.byType(Scrollable).first;
          final press = find.byType(FilledButton);
          await tester.scrollUntilVisible(press, 200, scrollable: list);
          await tester.tap(press);
          await settle(tester);
          await tester.scrollUntilVisible(find.byType(TextButton).last, 200, scrollable: list);
          expect(tester.takeException(), isNull);
        });
      }
    }
  }
}
