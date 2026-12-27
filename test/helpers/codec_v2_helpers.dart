// In-memory encoding and decoding of v2 sidecars for the tests, with all assets embedded.

import 'dart:convert';
import 'dart:typed_data';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/persistence/asset_store.dart';
import 'package:e4pix/persistence/codec_v2/codec_v2.dart';

/// Fixed writer for v2 files, because the round-trip tests compare bytes.
final kTestWriter = RawJson(const {'app': 'e4pix-test', 'at': '2026-11-02T00:00:00.000Z'});

/// Decodes v2 bytes into the file model, with all assets embedded.
SidecarV2 decodeV2Bytes(List<int> bytes, {List<String>? unknowns}) {
  final json = jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
  return SidecarV2Codec.decode(
    json,
    pixels: AssetStore.loadEmbedded(json['assets']),
    unknowns: unknowns,
  );
}

/// Encodes the file model into v2 bytes, with all assets embedded.
Uint8List encodeV2Bytes(SidecarV2 f, {RawJson? writer}) =>
    SidecarV2Codec.toBytes(SidecarV2Codec.encodeEmbedded(f, writer: writer));
