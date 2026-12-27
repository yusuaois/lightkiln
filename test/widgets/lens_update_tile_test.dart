// Updating the lens database in the settings: leaving the page before the result still reports it
// and causes no error.
import 'dart:async';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:lightkiln/services/lens/lensfun_database.dart';
import 'package:lightkiln/services/lens/lensfun_update_service.dart';
import 'package:lightkiln/widgets/settings/about_tiles.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import '../helpers/translations.dart';

/// The bundled database is already in place.
class _Released extends LensfunDatabase {
  _Released() : super.forTest('');
  @override
  Future<void> ensureReleased() async {}
}

void main() {
  late Directory dir;

  setUp(() {
    loadTranslations('zh-CN');
    SharedPreferences.setMockInitialValues({});
    dir = Directory.systemTemp.createTempSync('lightkiln_lens_');
    const paths = MethodChannel('plugins.flutter.io/path_provider');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(paths, (_) async => dir.path);
    LensfunDatabase.debugOverride = _Released();
    addTearDown(() {
      messenger.setMockMethodCallHandler(paths, null);
      LensfunDatabase.debugOverride = null;
      dir.deleteSync(recursive: true);
    });
  });

  /// Presses update, goes back before [reply] arrives, and then waits for [said] on the outer page.
  Future<void> leave(WidgetTester tester, http.Response reply, String said) async {
    final answer = Completer<http.Response>();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute<void>(builder: (_) => const Scaffold(body: LensfunDatabaseTile())),
              ),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    await http.runWithClient(() async {
      await tester.tap(find.byType(LensfunDatabaseTile));
    }, () => MockClient((request) async {
      if (request.url.host == 'api.github.com') return answer.future;
      final zip = Archive()..addFile(ArchiveFile.string('lensfun-abc/data/db/a.xml', '<lensdatabase/>'));
      return http.Response.bytes(ZipEncoder().encodeBytes(zip), 200);
    }));
    await tester.pump();
    Navigator.of(tester.element(find.byType(LensfunDatabaseTile))).pop();
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(find.byType(LensfunDatabaseTile), findsNothing);
    answer.complete(reply);
    final sw = Stopwatch()..start();
    while (find.byType(SnackBar).evaluate().isEmpty && sw.elapsed < const Duration(seconds: 10)) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 3)));
      await tester.pump(const Duration(milliseconds: 20));
    }
    expect(find.textContaining(said), findsOneWidget);
  }

  testWidgets('back while waiting, no connection: reported on the outer page', (tester) async {
    await leave(tester, http.Response('', 500), '检查更新失败');
  });

  testWidgets('back while waiting, updated: reported on the outer page', (tester) async {
    await leave(tester, http.Response('[{"sha": "abc"}]', 200), '数据库更新成功');
    expect(File(p.join(dir.path, 'lensfun', 'a.xml')).existsSync(), isTrue);
    expect(await LensfunUpdateService.localSha(), 'abc');
  });
}
