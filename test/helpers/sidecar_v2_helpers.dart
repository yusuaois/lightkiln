// sidecar v2 测试共用：v1 fixtures、迁移

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/persistence/asset_store.dart';
import 'package:e4pix/persistence/codec_v2/codec_v2.dart';
import 'package:e4pix/persistence/migrations/v1_to_v2.dart';
import 'package:e4pix/persistence/sidecar_envelope.dart';

export 'codec_v2_helpers.dart';

const kV1FixtureDir = 'test/fixtures/sidecar_v1';
const _suffix = '.e4pix.json';

/// fixtures 的源图（`golden_source.dart`，1200×800，横向 RAW 的约定）
const kFixtureSource = SourceInfo(
  1200,
  800,
  orientation: SourceOrientation.libraw(0),
  decoder: SourceDecoder.libraw('0.22.0', Demosaic.ppg),
);

List<String> v1FixtureNames() {
  final names =
      Directory(kV1FixtureDir)
          .listSync()
          .whereType<File>()
          .map((f) => p.basename(f.path))
          .where((n) => n.endsWith(_suffix))
          .map((n) => n.substring(0, n.length - _suffix.length))
          .toList()
        ..sort();
  return names;
}

Uint8List v1FixtureBytes(String name) =>
    File(p.join(kV1FixtureDir, '$name$_suffix')).readAsBytesSync();

Map<String, dynamic> v1FixtureJson(String name) =>
    jsonDecode(utf8.decode(v1FixtureBytes(name))) as Map<String, dynamic>;

/// fixture 迁移成 v2 JSON（与读文件时的路径相同：资产先读好放进上下文）
Map<String, dynamic> migrateFixture(String name, {SourceInfo source = kFixtureSource}) {
  final json = v1FixtureJson(name);
  return const V1ToV2().migrate(
    json,
    MigrationContext(
      source: source,
      assetPixels: AssetStore.loadEmbedded(json['assets']),
    ),
  );
}

/// fixture 迁移成 v2 文件模型
SidecarV2 migrateFixtureModel(String name, {SourceInfo source = kFixtureSource}) {
  final json = v1FixtureJson(name);
  return V1ToV2.toModel(json, source, AssetStore.loadEmbedded(json['assets']));
}
