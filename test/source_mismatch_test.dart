// Geometry mismatch: when the recorded source size differs from this photo, it opens read-only and
// is neither written nor deleted. "Remap to this size" first backs up the original as .v2.bak and
// then writes the scaled document, which can be edited and saved as usual.
//
// Real files and the real call path: import (addFiles), edit (DocumentNotifier), change the rating,
// remapToSource.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/vec.dart';
import 'package:lightkiln/persistence/codec_v2/sidecar_v2.dart';
import 'package:lightkiln/persistence/codec_v2/sidecar_v2_io.dart';
import 'package:lightkiln/persistence/sidecar_envelope.dart';
import 'package:lightkiln/services/image/source_probe.dart';
import 'package:lightkiln/state/providers.dart';

/// The grid now decoded from the photo, unlike the recorded 602×400.
const _actual = SourceInfo(600, 400);
const _recorded = SourceInfo(602, 400);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory dir;
  late ProviderContainer c;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    SourceProbe.debugClear();
    SourceProbe.debugOverride = (_) async => _actual;
    dir = await Directory.systemTemp.createTemp('lightkiln_mismatch_');
    c = ProviderContainer(
      overrides: [
        activeSourceInfoProvider.overrideWith(
          (ref) => ref.watch(activeShotPathProvider) == null ? null : _actual,
        ),
      ],
    );
    c.listen(documentProvider, (_, _) {});
    addTearDown(() async {
      await c.read(sidecarSyncProvider.notifier).settle();
      SourceProbe.debugOverride = null;
      await dir.delete(recursive: true);
    });
  });

  test('opens read-only: neither edits nor the rating are written; remapping backs up to .v2.bak, writes the scaled document and makes it editable', () async {
    final photo = p.join(dir.path, 'a.jpg');
    File(photo).writeAsBytesSync([0, 1, 2, 3]);
    const recordedCenter = Vec2(301, 200);
    final original = SidecarV2Io.encodeEmbeddedBytes(
      SidecarV2(
        rating: 2,
        document: EditDocument(
          source: _recorded,
          develop: const DevelopParams(exposure: 1),
          locals: [
            LocalAdjustment(
              id: const NodeId('l_r'),
              components: const [
                RadialGradientComponent(
                  id: NodeId('c_r'),
                  center: recordedCenter,
                  rx: 100,
                  ry: 50,
                ),
              ],
              effect: ParamsEffect(LocalParamValues(const {'exposure': 1})),
            ),
          ],
        ),
      ),
    );
    final sidecar = File(SidecarV2Io.sidecarPath(photo))..writeAsBytesSync(original);

    await c.read(shotsNotifierProvider.notifier).addFiles([photo]);
    final status = c.read(sidecarSyncProvider.notifier).statusOf(photo);
    expect(status, isA<SidecarLoaded>());
    expect((status as SidecarLoaded).sourceMismatch, isTrue);
    expect(c.read(documentProvider).readOnly, isTrue);
    // For display it is scaled to the decoded grid, without saving.
    expect(c.read(renderDocumentProvider)!.source.width, 600);

    // Read-only: the edit is refused, and the rating is not written.
    c.read(documentProvider.notifier).apply(
      (d) => d.copyWith(develop: d.develop.copyWith(exposure: 2)),
    );
    expect(c.read(documentProvider).doc!.develop.exposure, 1);
    c.read(shotsNotifierProvider.notifier).updateRating(photo, 5);
    await c.read(sidecarSyncProvider.notifier).settle();
    expect(sidecar.readAsBytesSync(), original);

    // Remap to the new size.
    final remapped = await c
        .read(sidecarSyncProvider.notifier)
        .remapToSource(photo, _actual);
    expect(remapped, isNotNull);
    expect(
      File(SidecarEnvelope.backupPath(sidecar.path, kSidecarV2Version)).readAsBytesSync(),
      original,
      reason: 'backs up the original as .v2.bak first',
    );
    final onDisk = jsonDecode(sidecar.readAsStringSync()) as Map;
    expect((onDisk['source'] as Map)['w'], 600);
    final g = c.read(documentProvider).doc!.locals.single.components.single
        as RadialGradientComponent;
    expect(g.center.x, closeTo(301 * 600 / 602, 1e-9));
    expect(c.read(documentProvider).readOnly, isFalse);

    // Edits and saves work as usual afterwards.
    c.read(documentProvider.notifier).apply(
      (d) => d.copyWith(develop: d.develop.copyWith(exposure: 0.5)),
    );
    await c.read(sidecarSyncProvider.notifier).settle();
    final saved = jsonDecode(sidecar.readAsStringSync()) as Map;
    expect(((saved['document'] as Map)['develop'] as Map)['exposure'], 0.5);
  });
}
