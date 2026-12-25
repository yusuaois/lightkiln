// 选照片导入（测试在电脑上跑，走的是选文件那一条）：几处按钮是同一件事
import 'dart:io';

import 'package:e4pix/state/providers.dart';
import 'package:e4pix/widgets/preview/preview_area.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import '../helpers/develop_harness.dart';
import '../helpers/temp_dir.dart';

class _Image extends ImageNotifier {
  _Image(this.error);
  final Object? error;

  @override
  Future<DecodedImageState?> build() async => error == null ? null : throw error!;
}

void main() {
  /// 选文件时选了 [paths]；null 是取消
  void pick(WidgetTester tester, List<String>? paths) {
    const picker = MethodChannel('miguelruivo.flutter.plugins.filepicker');
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      picker,
      (_) async => paths == null
          ? null
          : [
              for (final path in paths) {'path': path, 'name': p.basename(path), 'size': 4},
            ],
    );
    addTearDown(() => messenger.setMockMethodCallHandler(picker, null));
  }

  /// 点 [button]，等导入读完
  Future<void> tapImport(WidgetTester tester, Finder button) async {
    await tester.tap(button);
    for (var i = 0; i < 20; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
      await tester.pump(const Duration(milliseconds: 20));
    }
  }

  List<String> listed(ProviderContainer c) => [for (final s in c.read(shotsNotifierProvider)) s.filename];

  for (final (name, size) in const [('横的', Size(1400, 900)), ('竖的', Size(420, 900))]) {
    testWidgets('$name布局上的按钮：选了的加进列表，取消不动', (tester) async {
      final h = await DevelopHarness.pump(tester, size: size);
      final button = find.byIcon(Icons.add_photo_alternate_outlined);
      pick(tester, null);
      await tapImport(tester, button);
      expect(listed(h.c), ['a.jpg', 'b.jpg']);
      final more = [for (final name in ['c.arw', 'd.png']) p.join(p.dirname(h.a), name)];
      for (final path in more) {
        File(path).writeAsBytesSync([0, 1, 2, 3]);
      }
      pick(tester, more);
      await tapImport(tester, button);
      expect(listed(h.c), ['a.jpg', 'b.jpg', 'c.arw', 'd.png']);
      await h.finish();
    });
  }

  for (final (name, error) in [('开始页', null), ('打不开的提示', StateError('打不开'))]) {
    testWidgets('$name上的按钮', (tester) async {
      SharedPreferences.setMockInitialValues({'sidecar_enabled': false});
      final dir = Directory.systemTemp.createTempSync('e4pix_import_button_');
      addTearDown(() => deleteTempDir(dir));
      final path = p.join(dir.path, 'a.jpg');
      File(path).writeAsBytesSync([0, 1, 2, 3]);
      final c = ProviderContainer(overrides: [imageNotifierProvider.overrideWith(() => _Image(error))]);
      addTearDown(c.dispose);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: c,
          child: const MaterialApp(home: Scaffold(body: PreviewArea())),
        ),
      );
      await tester.pump();
      await tester.pump();
      pick(tester, [path]);
      await tapImport(tester, find.byIcon(Icons.folder_open));
      expect(listed(c), ['a.jpg']);
    });
  }
}
