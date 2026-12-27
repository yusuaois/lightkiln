// After a photo change, a photo without edits waits until it is decoded and gets a document with
// its own size, not that of the previous photo.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lightkiln/persistence/codec_v2/sidecar_v2_io.dart';
import 'package:lightkiln/services/image/source_probe.dart';
import 'package:lightkiln/state/providers.dart';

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
    dir = Directory.systemTemp.createTempSync('lightkiln_switch_source_');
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

  test('a photo of another size has no document and cannot be edited until it is decoded, then has its own size', () async {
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
    final source = (jsonDecode(File(SidecarV2Io.sidecarPath(tall)).readAsStringSync()) as Map)['source'] as Map;
    expect((source['w'], source['h']), (400, 600));
  });

  test('switching back before the new photo is decoded: the earlier image is still there, so the document is available at once', () async {
    await decoded(wide, 600, 400);
    select(tall);
    select(wide);
    expect((shown().path, size()), (wide, (600, 400)));
  });

  for (final (width, height) in [(400, 600), (600, 400)]) {
    test('a photo already decoded at the moment of the switch ($width×$height) has its document at once, with the size recorded for that photo', () async {
      await decoded(wide, 600, 400);
      await decoded(tall, width, height);
      select(tall);
      expect((size(), shown().readOnly), ((width, height), false));
      expect([SourceProbe.peek(wide)?.width, SourceProbe.peek(tall)?.width], [600, width]);
    });
  }

  test("a photo with edits shows its saved document at once and does not become read-only because of the previous photo's size", () async {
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
