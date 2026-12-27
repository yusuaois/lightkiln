// Helpers for the v2 sidecar tests: v1 fixtures and migration.

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/persistence/asset_store.dart';
import 'package:lightkiln/persistence/codec_v2/codec_v2.dart';
import 'package:lightkiln/persistence/migrations/v1_to_v2.dart';
import 'package:lightkiln/persistence/sidecar_envelope.dart';

export 'codec_v2_helpers.dart';

const kV1FixtureDir = 'test/fixtures/sidecar_v1';
const _suffix = '.e4pix.json';

/// Source image of the fixtures (`golden_source.dart`, 1200×800, following the convention for
/// landscape RAWs).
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

/// Migrates a fixture to v2 JSON, the way a file is read: assets are read first and put into the
/// context.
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

/// Migrates a fixture to the v2 file model.
SidecarV2 migrateFixtureModel(String name, {SourceInfo source = kFixtureSource}) {
  final json = v1FixtureJson(name);
  return V1ToV2.toModel(json, source, AssetStore.loadEmbedded(json['assets']));
}
