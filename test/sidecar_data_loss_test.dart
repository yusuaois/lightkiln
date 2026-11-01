// 阶段 2.0 附带验证：01-audit.md §7「会静默丢失数据的路径」
//
// 断言写的是 硬约束「Never silently drop user data」：
// sidecar 里有一处读不懂，也只能丢那一处，其余编辑必须读回来；读不懂的部分
// 在下次写入时也不能被删掉。失败的用例用于固定现状。
//
// 用真实文件读写（SidecarService.read / write），sidecar 写在临时目录里。

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/models/adjustment_params.dart';
import 'package:e4pix/core/models/local_adjustment.dart';
import 'package:e4pix/core/models/mask_shape.dart';
import 'package:e4pix/core/models/tethered_shot.dart';
import 'package:e4pix/services/export/sidecar_service.dart';

void main() {
  late Directory dir;
  late String rawPath;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('e4pix_sidecar_test_');
    rawPath = '${dir.path}${Platform.pathSeparator}IMG_0001.ARW';
  });

  tearDown(() async {
    await dir.delete(recursive: true);
  });

  /// 一份正常的 sidecar：曝光 +1，一个线性渐变局部调整
  Map<String, dynamic> baseSidecar() {
    const params = AdjustmentParams(
      exposure: 1.0,
      locals: [
        LocalAdjustment(
          id: 'm_1',
          name: 'Linear 1',
          mask: LinearGradientMask(startX: 0.5, startY: 0, endX: 0.5, endY: 1),
        ),
      ],
    );
    return {
      'version': 1,
      'params': params.toJson(),
      'rating': 3,
      'flag': 'none',
    };
  }

  Future<void> writeRaw(Map<String, dynamic> j) =>
      File(SidecarService.sidecarPath(rawPath)).writeAsString(jsonEncode(j));

  test('对照：正常 sidecar 能完整读回', () async {
    await writeRaw(baseSidecar());
    final d = await SidecarService.read(rawPath);
    expect(d, isNotNull);
    expect(d!.params.exposure, 1.0);
    expect(d.params.locals, hasLength(1));
  });

  test('[§7-3] 一个 mark 缺 createdAt 时，其余编辑仍应读回', () async {
    final j = baseSidecar();
    (j['params'] as Map<String, dynamic>)['brushMarks'] = {
      'spot_removal': [
        {
          'source': [0.1, 0.1],
          'target': [0.2, 0.2],
          'radius': 0.02,
          'hardness': 1.0,
          // 无 createdAt：ADDING_A_BRUSH.md:101 把它定为 required
        },
      ],
    };
    await writeRaw(j);
    final d = await SidecarService.read(rawPath);
    expect(
      d?.params.exposure,
      1.0,
      reason: 'read() 返回 ${d == null ? 'null（整份 sidecar 被当作不存在）' : '非 null'}',
    );
  });

  test('[§7-3] 出现未知的蒙版类型时，其余局部调整仍应读回', () async {
    final j = baseSidecar();
    final locals =
        (j['params'] as Map<String, dynamic>)['locals'] as List<dynamic>;
    locals.add({
      'id': 'm_2',
      'name': 'Future mask',
      'enabled': true,
      'params': <String, dynamic>{},
      'mask': {'type': 'polygon', 'points': <dynamic>[]},
    });
    await writeRaw(j);
    final d = await SidecarService.read(rawPath);
    expect(
      d?.params.locals.length,
      greaterThanOrEqualTo(1),
      reason: 'read() 返回 ${d == null ? 'null（整份 sidecar 被当作不存在）' : '非 null'}',
    );
  });

  test('[§7-3] 出现未知的枚举值时，其余编辑仍应读回', () async {
    final j = baseSidecar();
    (j['params'] as Map<String, dynamic>)['brushMarks'] = {
      'dodge_burn': [
        {
          'targetX': 0.5,
          'targetY': 0.5,
          'radius': 0.02,
          'hardness': 0.5,
          'mode': 'futureMode',
          'range': 'midtones',
          'exposure': 0.2,
          'createdAt': '2026-10-01T00:00:00.000Z',
        },
      ],
    };
    await writeRaw(j);
    final d = await SidecarService.read(rawPath);
    expect(
      d?.params.exposure,
      1.0,
      reason: 'read() 返回 ${d == null ? 'null（整份 sidecar 被当作不存在）' : '非 null'}',
    );
  });

  test('[§7-2] 未知画笔 id 的 marks 在读 → 写一轮后不应被删掉', () async {
    final j = baseSidecar();
    (j['params'] as Map<String, dynamic>)['brushMarks'] = {
      'future_brush': [
        {'x': 0.5, 'y': 0.5, 'createdAt': '2026-10-01T00:00:00.000Z'},
      ],
    };
    await writeRaw(j);
    final d = await SidecarService.read(rawPath);
    expect(d, isNotNull);
    // 模拟用户随后做了一次编辑，app 防抖写回
    await SidecarService.write(
      rawPath,
      params: d!.params.copyWith(exposure: 1.5),
      rating: d.rating,
      flag: ShotFlag.none,
      expected: d.fingerprint!,
    );
    final after =
        jsonDecode(await File(SidecarService.sidecarPath(rawPath)).readAsString())
            as Map<String, dynamic>;
    final marks =
        (after['params'] as Map<String, dynamic>)['brushMarks'] as Map?;
    expect(
      marks?.containsKey('future_brush'),
      isTrue,
      reason: '写回后的 brushMarks：$marks',
    );
  });

  test('[§0-7] baseRaster（SAM / 智能选区结果）写入后应能读回', () async {
    final raster = Uint8List.fromList(List.generate(16, (i) => i * 16));
    final params = AdjustmentParams(
      locals: [
        LocalAdjustment(
          id: 'm_sam',
          name: 'Subject',
          mask: BrushMask(baseRaster: raster, baseW: 4, baseH: 4),
        ),
      ],
    );
    await SidecarService.write(
      rawPath,
      params: params,
      rating: 0,
      flag: ShotFlag.none,
      expected: SidecarFingerprint.absent,
    );
    final d = await SidecarService.read(rawPath);
    final m = d?.params.locals.first.mask as BrushMask?;
    expect(
      m?.baseRaster,
      isNotNull,
      reason: '读回的 BrushMask：baseRaster=${m?.baseRaster}, baseW=${m?.baseW}, baseH=${m?.baseH}',
    );
  });
}
