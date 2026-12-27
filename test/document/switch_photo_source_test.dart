// After a photo change, a photo without edits waits until it is decoded and gets a document with
// its own size, not that of the previous photo.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:e4pix/services/export/sidecar_service.dart';
import 'package:e4pix/services/image/source_probe.dart';
import 'package:e4pix/state/providers.dart';

/// The test provides the decoded image. After a photo change it stays that of the previous photo
/// until the new one is decoded.
class _Decoded extends ImageNotifier {
  @override
  Future<DecodedImageState?> build() async => null;

  Future<void> show(String path, int width, int height) async => state = AsyncData(
    DecodedImageState(
      path: path,
      uiImage: await createTestImage(width: 4, height: 4),
      width: width,
      height: height,
      bitsPerChannel: 8,
      decodeTime: Duration.zero,
      convertTime: Duration.zero,
    ),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory dir;
  late ProviderContainer c;
  late String wide, tall;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    SourceProbe.debugClear();
    SourceProbe.debugOverride = (_) async => null;
    dir = Directory.systemTemp.createTempSync('e4pix_switch_source_');
    c = ProviderContainer(overrides: [imageNotifierProvider.overrideWith(_Decoded.new)]);
    c.listen(documentProvider, (_, _) {});
    addTearDown(() {
      c.dispose();
      SourceProbe.debugOverride = null;
      dir.deleteSync(recursive: true);
    });
    String photo(String name) => (File(p.join(dir.path, name))..writeAsBytesSync([0, 1, 2, 3])).path;
    [wide, tall] = [photo('wide.jpg'), photo('tall.jpg')];
    await c.read(shotsNotifierProvider.notifier).addFiles([wide, tall]);
  });

  Future<void> decoded(String path, int width, int height) async {
    await (c.read(imageNotifierProvider.notifier) as _Decoded).show(path, width, height);
    await pumpEventQueue();
  }

  void select(String path) =>
      c.read(selectShotProvider)(c.read(shotsNotifierProvider.notifier).shotByPath(path)!);
  void edit() =>
      c.read(documentProvider.notifier).apply((d) => d.copyWith(develop: d.develop.copyWith(exposure: 0.5)));
  DocumentState shown() => c.read(documentProvider);
  (int, int)? size() => shown().doc == null ? null : (shown().doc!.source.width, shown().doc!.source.height);

  test('切到宽高不同的一张：解码完之前没有文档、不能改，解码完是它自己的尺寸，能改', () async {
    await decoded(wide, 600, 400);
    expect(size(), (600, 400));

    select(tall);
    expect(size(), isNull);
    edit();
    expect(c.read(shotsNotifierProvider.notifier).shotByPath(tall)!.document, isNull);

    await decoded(tall, 400, 600);
    expect((size(), shown().readOnly), ((400, 600), false));
    edit();
    await c.read(sidecarSyncProvider.notifier).settle();
    final source = (jsonDecode(File(SidecarService.sidecarPath(tall)).readAsStringSync()) as Map)['source'] as Map;
    expect((source['w'], source['h']), (400, 600));
  });

  test('新的一张解码完之前切回来：前一张的结果还在，马上有文档', () async {
    await decoded(wide, 600, 400);
    select(tall);
    select(wide);
    expect((shown().path, size()), (wide, (600, 400)));
  });

  for (final (width, height) in [(400, 600), (600, 400)]) {
    test('切过去的那一刻它的解码结果已经在了（$width×$height）：马上有文档，尺寸记在它自己名下', () async {
      await decoded(wide, 600, 400);
      await decoded(tall, width, height);
      select(tall);
      expect((size(), shown().readOnly), ((width, height), false));
      expect([SourceProbe.peek(wide)?.width, SourceProbe.peek(tall)?.width], [600, width]);
    });
  }

  test('有编辑的一张：切过去马上是它存过的文档，不因为前一张的尺寸变成只读', () async {
    await decoded(tall, 400, 600);
    select(tall);
    await pumpEventQueue();
    edit();
    await decoded(wide, 600, 400);
    select(wide);
    await pumpEventQueue();
    expect(size(), (600, 400));
    select(tall);
    expect((size(), shown().readOnly, shown().doc!.develop.exposure), ((400, 600), false, 0.5));
  });
}
