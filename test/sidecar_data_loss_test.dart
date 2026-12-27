// Paths that could silently drop user data.
//
// When one thing in a sidecar is unreadable, only that thing may be lost. All other edits must be
// read back, and the unreadable part must not be deleted by the next write.
//
// Reads and writes real files (SidecarService.read / write) in a temp folder.

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/models/adjustment_params.dart';
import 'package:lightkiln/core/models/local_adjustment.dart';
import 'package:lightkiln/core/models/mask_shape.dart';
import 'package:lightkiln/core/models/tethered_shot.dart';
import 'package:lightkiln/services/export/sidecar_service.dart';

void main() {
  late Directory dir;
  late String rawPath;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('lightkiln_sidecar_test_');
    rawPath = '${dir.path}${Platform.pathSeparator}IMG_0001.ARW';
  });

  tearDown(() async {
    await dir.delete(recursive: true);
  });

  /// A normal sidecar: exposure +1 and a local adjustment with a linear gradient.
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

  test('control: a normal sidecar is read back completely', () async {
    await writeRaw(baseSidecar());
    final d = await SidecarService.read(rawPath);
    expect(d, isNotNull);
    expect(d!.params.exposure, 1.0);
    expect(d.params.locals, hasLength(1));
  });

  test('a mark without createdAt: the other edits are still read', () async {
    final j = baseSidecar();
    (j['params'] as Map<String, dynamic>)['brushMarks'] = {
      'spot_removal': [
        {
          'source': [0.1, 0.1],
          'target': [0.2, 0.2],
          'radius': 0.02,
          'hardness': 1.0,
          // No createdAt, which is a required field.
        },
      ],
    };
    await writeRaw(j);
    final d = await SidecarService.read(rawPath);
    expect(
      d?.params.exposure,
      1.0,
      reason: 'read() returned ${d == null ? 'null (the whole sidecar counts as missing)' : 'a value'}',
    );
  });

  test('an unknown mask type: the other local adjustments are still read', () async {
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
      reason: 'read() returned ${d == null ? 'null (the whole sidecar counts as missing)' : 'a value'}',
    );
  });

  test('an unknown enum value: the other edits are still read', () async {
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
      reason: 'read() returned ${d == null ? 'null (the whole sidecar counts as missing)' : 'a value'}',
    );
  });

  test('marks of an unknown brush id are not deleted by reading and then writing', () async {
    final j = baseSidecar();
    (j['params'] as Map<String, dynamic>)['brushMarks'] = {
      'future_brush': [
        {'x': 0.5, 'y': 0.5, 'createdAt': '2026-10-01T00:00:00.000Z'},
      ],
    };
    await writeRaw(j);
    final d = await SidecarService.read(rawPath);
    expect(d, isNotNull);
    // An edit by the user afterwards, which the app writes back after the debounce.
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
      reason: 'brushMarks after the write: $marks',
    );
  });

  test('baseRaster (result of SAM or smart select) can be read back after a write', () async {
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
      reason: 'BrushMask read back: baseRaster=${m?.baseRaster}, baseW=${m?.baseW}, baseH=${m?.baseH}',
    );
  });
}
