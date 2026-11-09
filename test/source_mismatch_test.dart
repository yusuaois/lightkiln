// 几何不匹配（Q8）：sidecar 记录的源图尺寸与这张图不一致时只读打开，不写也不删；「按比例重映射」
// 先把原文件备份成 .v2.bak，再写入按比例换算的文档，之后正常编辑和保存。
// 真实文件、真实调用路径：导入（addFiles）、编辑（DocumentNotifier）、改星级、remapToSource
import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/persistence/codec_v2/sidecar_v2.dart';
import 'package:e4pix/persistence/codec_v2/sidecar_v2_io.dart';
import 'package:e4pix/persistence/sidecar_envelope.dart';
import 'package:e4pix/services/image/source_probe.dart';
import 'package:e4pix/state/providers.dart';

/// 照片现在解码出的网格（与 sidecar 记录的 602×400 不同）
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
    dir = await Directory.systemTemp.createTemp('e4pix_mismatch_');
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

  test('只读打开：编辑、改星级都不写；按比例重映射后备份 .v2.bak、写入换算后的文档、恢复可编辑', () async {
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
    // 显示时换算到解码出的网格（不保存）
    expect(c.read(renderDocumentProvider)!.source.width, 600);

    // 只读：编辑被拒绝；改星级不写
    c.read(documentProvider.notifier).apply(
      (d) => d.copyWith(develop: d.develop.copyWith(exposure: 2)),
    );
    expect(c.read(documentProvider).doc!.develop.exposure, 1);
    c.read(shotsNotifierProvider.notifier).updateRating(photo, 5);
    await c.read(sidecarSyncProvider.notifier).settle();
    expect(sidecar.readAsBytesSync(), original);

    // 按比例重映射
    final remapped = await c
        .read(sidecarSyncProvider.notifier)
        .remapToSource(photo, _actual);
    expect(remapped, isNotNull);
    expect(
      File(SidecarEnvelope.backupPath(sidecar.path, kSidecarV2Version)).readAsBytesSync(),
      original,
      reason: '先把原文件备份成 .v2.bak',
    );
    final onDisk = jsonDecode(sidecar.readAsStringSync()) as Map;
    expect((onDisk['source'] as Map)['w'], 600);
    final g = c.read(documentProvider).doc!.locals.single.components.single
        as RadialGradientComponent;
    expect(g.center.x, closeTo(301 * 600 / 602, 1e-9));
    expect(c.read(documentProvider).readOnly, isFalse);

    // 之后正常编辑、保存
    c.read(documentProvider.notifier).apply(
      (d) => d.copyWith(develop: d.develop.copyWith(exposure: 0.5)),
    );
    await c.read(sidecarSyncProvider.notifier).settle();
    final saved = jsonDecode(sidecar.readAsStringSync()) as Map;
    expect(((saved['document'] as Map)['develop'] as Map)['exposure'], 0.5);
  });
}
