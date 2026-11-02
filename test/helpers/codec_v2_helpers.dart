// sidecar v2 测试共用：内存里的编解码（资产全部嵌入）

import 'dart:convert';
import 'dart:typed_data';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/persistence/asset_store.dart';
import 'package:e4pix/persistence/codec_v2/codec_v2.dart';

/// 写 v2 文件时固定的 writer（往返测试要逐字节比较）
final kTestWriter = RawJson(const {'app': 'e4pix-test', 'at': '2026-11-02T00:00:00.000Z'});

/// v2 字节 → 文件模型（资产全部嵌入）
SidecarV2 decodeV2Bytes(List<int> bytes, {List<String>? unknowns}) {
  final json = jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
  return SidecarV2Codec.decode(
    json,
    pixels: AssetStore.loadEmbedded(json['assets']),
    unknowns: unknowns,
  );
}

/// 文件模型 → v2 字节（资产全部嵌入）
Uint8List encodeV2Bytes(SidecarV2 f, {RawJson? writer}) =>
    SidecarV2Codec.toBytes(SidecarV2Codec.encodeEmbedded(f, writer: writer));
