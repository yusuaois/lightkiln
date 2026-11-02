import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/render/hi_res/hi_res_pyramid.dart';

void main() {
  group('pyramidLevelCount', () {
    test('4000×3000 → 4 级（L0..L3）', () {
      expect(pyramidLevelCount(const Size(4000, 3000)), 4);
    });

    test('512×512 → 2 级（L0=512, L1=256）', () {
      expect(pyramidLevelCount(const Size(512, 512)), 2);
    });

    test('小于最小边长的图 → 仅 1 级', () {
      expect(pyramidLevelCount(const Size(200, 100)), 1);
    });
  });

  group('selectPyramidLevel', () {
    // 桌面上的选择规则。flutter test 里 defaultTargetPlatform 默认是 Android，
    // Android 的临时上限见下一组
    setUp(() => debugDefaultTargetPlatformOverride = TargetPlatform.windows);
    tearDown(() => debugDefaultTargetPlatformOverride = null);

    // 统一场景：full 4000×3000，display 800×600（scale 5x 到真实像素）
    const full = Size(4000, 3000);
    const display = Size(800, 600);

    test('低 zoom 1.5x（dpr1）→ L1（½ 足够清晰）', () {
      final k = selectPyramidLevel(
        zoom: 1.5,
        devicePixelRatio: 1.0,
        displaySize: display,
        fullOutSize: full,
      );
      expect(k, 1);
    });

    test('中 zoom 3x（dpr1）→ L0（需接近全分辨率）', () {
      final k = selectPyramidLevel(
        zoom: 3.0,
        devicePixelRatio: 1.0,
        displaySize: display,
        fullOutSize: full,
      );
      expect(k, 0);
    });

    test('zoom 2.0（dpr1）→ L1（1:1 阈值下无需全尺寸）', () {
      final k = selectPyramidLevel(
        zoom: 2.0,
        devicePixelRatio: 1.0,
        displaySize: display,
        fullOutSize: full,
      );
      expect(k, 1);
    });

    test('100% zoom 5x → L0（真实像素）', () {
      final k = selectPyramidLevel(
        zoom: 5.0,
        devicePixelRatio: 1.0,
        displaySize: display,
        fullOutSize: full,
      );
      expect(k, 0);
    });

    test('高 dpr（视网膜）→ 更倾向高分辨率 L0', () {
      final k = selectPyramidLevel(
        zoom: 1.5,
        devicePixelRatio: 2.0,
        displaySize: display,
        fullOutSize: full,
      );
      expect(k, 0);
    });

    test('小图 2000×1500 在 1.5x → L0（半尺寸仍不够）', () {
      final k = selectPyramidLevel(
        zoom: 1.5,
        devicePixelRatio: 1.0,
        displaySize: display,
        fullOutSize: const Size(2000, 1500),
      );
      expect(k, 0);
    });

    test('结果不超过最大层级', () {
      final k = selectPyramidLevel(
        zoom: 1.0,
        devicePixelRatio: 1.0,
        displaySize: display,
        fullOutSize: full,
      );
      expect(k, inInclusiveRange(0, pyramidLevelCount(full) - 1));
    });
  });

  // 临时措施（S8 B6），阶段 6 随逐 tile 渲染删除：Android 上超清最细只到 L1
  group('Android 上最细只到 L1（临时）', () {
    const display = Size(800, 600);
    tearDown(() => debugDefaultTargetPlatformOverride = null);

    int select(Size full, {required double zoom, TargetPlatform? platform}) {
      debugDefaultTargetPlatformOverride = platform;
      return selectPyramidLevel(
        zoom: zoom,
        devicePixelRatio: 1.0,
        displaySize: display,
        fullOutSize: full,
      );
    }

    test('需要全尺寸的放大倍数：Android 给 L1，桌面仍是 L0', () {
      const full = Size(6024, 4016);
      expect(select(full, zoom: 8, platform: TargetPlatform.android), 1);
      expect(hiResFinestLevel, 1);
      expect(select(full, zoom: 8, platform: TargetPlatform.windows), 0);
      expect(hiResFinestLevel, 0);
    });

    test('本来就选 L1 以上的倍数不变', () {
      const full = Size(6024, 4016);
      expect(
        select(full, zoom: 1.5, platform: TargetPlatform.android),
        select(full, zoom: 1.5, platform: TargetPlatform.windows),
      );
    });

    test('图小到只有 L0 时仍用 L0', () {
      const tiny = Size(200, 100);
      expect(select(tiny, zoom: 8, platform: TargetPlatform.android), 0);
    });
  });
}
