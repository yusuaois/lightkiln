// The line about the open photo in a log.
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/services/image/source_probe.dart';
import 'package:lightkiln/state/open_photo_line.dart';
import 'package:lightkiln/state/providers.dart';

import 'helpers/doc_v2_samples.dart';
import 'helpers/temp_dir.dart';

class _Image extends ImageNotifier {
  @override
  Future<DecodedImageState?> build() async => null;

  void show(String path, ui.Image image) => state = AsyncData(
    DecodedImageState(
      path: path,
      uiImage: image,
      width: image.width,
      height: image.height,
      bitsPerChannel: 8,
      decodeTime: Duration.zero,
      convertTime: Duration.zero,
    ),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('no photo, one that is not decoded yet, and one with edits', () async {
    SharedPreferences.setMockInitialValues({'sidecar_enabled': false});
    SourceProbe.debugOverride = (_) async => const SourceInfo(96, 64);
    addTearDown(() => SourceProbe.debugOverride = null);
    final image = await photoLikeSource(96, 64, seed: 3);
    addTearDown(image.dispose);
    final dir = Directory.systemTemp.createTempSync('lightkiln_open_photo_');
    addTearDown(() => deleteTempDir(dir));
    final photo = p.join(dir.path, 'day 1.jpg');
    File(photo).writeAsBytesSync([0, 1, 2, 3]);
    final container = ProviderContainer(overrides: [imageNotifierProvider.overrideWith(_Image.new)]);
    addTearDown(container.dispose);
    await container.read(imageNotifierProvider.future);
    expect(describeOpenPhoto(container), isNull);

    final shots = container.read(shotsNotifierProvider.notifier);
    await shots.addFiles([photo]);
    container.read(selectShotProvider)(shots.shotByPath(photo)!);
    expect(describeOpenPhoto(container), 'open: "day 1.jpg", not decoded, edits: no edits; 1 photos in the list');

    (container.read(imageNotifierProvider.notifier) as _Image).show(photo, image);
    container.read(documentProvider.notifier).apply((d) => d.copyWith(develop: d.develop.copyWith(exposure: 0.5)));
    expect(describeOpenPhoto(container), 'open: "day 1.jpg", 96x64, edits: exposure 0.50; 1 photos in the list');
  });
}
