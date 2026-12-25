import 'dart:convert';
import 'dart:typed_data';

import '../../core/document/document.dart';
import '../../core/models/tethered_shot.dart';
import '../../core/registry/json_support.dart';
import '../asset_store.dart';
import 'document_codec.dart';

/// v2 sidecar 的 schema 版本（§3.1.12）。阶段 5a 只有编解码和测试：app 仍然读写 v1
/// （`SidecarService`），5c 才切换
const kSidecarV2Version = 2;
const kSidecarSchema = 'e4pix.sidecar';

/// v2 sidecar 文件：文档 + 每张图的星级 / 旗标 + 读不懂的顶层键 + 原样带着的资产条目
final class SidecarV2 {
  final EditDocument document;
  final int rating;
  final ShotFlag flag;

  /// 文件里不认识的旗标（以后的版本加的）：[flag] 是没有旗标，写回去还是它，用户自己设了旗标才换掉
  final String? unknownFlag;

  /// 文件里的 `writer`（谁、什么时候写的）。读到什么就是什么；写入时由调用方换成新的
  final RawJson? writer;

  /// 顶层读不懂的键（含 `source` 子对象里的，见 [JsonExtras.nested]）
  final JsonExtras extras;

  /// 资产表里只被读不懂的项（`Unknown*` 占位）引用的条目：原样写回，不能当成孤儿清掉
  final Map<String, Object?> carriedAssets;

  SidecarV2({
    required this.document,
    this.rating = 0,
    this.flag = ShotFlag.none,
    this.unknownFlag,
    this.writer,
    JsonExtras? extras,
    this.carriedAssets = const {},
  }) : extras = extras ?? JsonExtras.empty;

  SidecarV2 copyWith({EditDocument? document, int? rating, ShotFlag? flag}) =>
      SidecarV2(
        document: document ?? this.document,
        rating: rating ?? this.rating,
        flag: flag ?? this.flag,
        unknownFlag: this.flag == ShotFlag.none && (flag ?? this.flag) == ShotFlag.none ? unknownFlag : null,
        writer: writer,
        extras: extras,
        carriedAssets: carriedAssets,
      );

  /// 没有任何要保存的内容：文档没有编辑、星级 0、无旗标、没有读不懂的东西。
  /// 这时写入等于删除 sidecar（只在用户改回默认时发生，见 [SidecarV2Io]）
  bool get isDefault =>
      rating == 0 &&
      flag == ShotFlag.none &&
      unknownFlag == null &&
      extras.isEmpty &&
      carriedAssets.isEmpty &&
      isDefaultDocument(document);

  /// 文档里没有任何要保存的内容，读不懂的数据也没有。还没有文档的也算
  static bool isDefaultDocument(EditDocument? d) =>
      d == null ||
      d.develop == DevelopParams.neutral &&
          d.geometry == DocumentGeometry.identity &&
          d.retouch.layers.isEmpty &&
          d.retouch.extras.isEmpty &&
          d.locals.isEmpty &&
          d.snapshots.isEmpty &&
          d.output == OutputParams.neutral &&
          d.extras.isEmpty;
}

/// 写进文件的 `writer`
RawJson sidecarWriter({String app = 'e4pix', DateTime? at}) => RawJson({
  'app': app,
  'at': (at ?? DateTime.now()).toUtc().toIso8601String(),
});

/// v2 sidecar 的文件级编解码（纯函数，可以在 isolate 里跑）
abstract final class SidecarV2Codec {
  /// 编码文档部分，收集引用到的资产（还没有资产表）
  static (Map<String, Object?>, Map<String, MaskAsset>) encodeDocument(
    SidecarV2 f,
  ) {
    final enc = DocumentEncoder.write();
    final doc = enc.document(f.document);
    return (
      doc,
      {
        for (final a in enc.assets.values)
          a.id: MaskAsset(a.pixels, a.width, a.height),
      },
    );
  }

  /// 拼成整个文件。[assetTable] 由 [embeddedAssetTable] 或 `AssetStore.store` 生成
  static Map<String, Object?> assemble(
    SidecarV2 f,
    Map<String, Object?> documentJson,
    Map<String, Object?> assetTable, {
    required RawJson writer,
  }) {
    final x = f.extras;
    return withExtras({
      'schema': kSidecarSchema,
      'version': kSidecarV2Version,
      'writer': writer.value,
      'source': sourceJson(f.document.source, x.nestedOf('source')),
      'rating': f.rating,
      'flag': f.unknownFlag ?? f.flag.name,
      'document': documentJson,
      if (assetTable.isNotEmpty) 'assets': assetTable,
    }, x);
  }

  /// 资产全部嵌入（base64 PNG）的资产表：新的在前（按第一次引用的顺序），原样带着的在后
  static Map<String, Object?> embeddedAssetTable(
    Map<String, MaskAsset> assets,
    Map<String, Object?> carried,
  ) => {
    for (final a in assets.values) a.id: AssetStore.embeddedEntry(a),
    for (final e in carried.entries)
      if (!assets.containsKey(e.key)) e.key: e.value,
  };

  /// 整个文件编码成 JSON 对象，资产全部嵌入（迁移、测试、内存里的往返）
  static Map<String, Object?> encodeEmbedded(SidecarV2 f, {RawJson? writer}) {
    final (doc, assets) = encodeDocument(f);
    return assemble(
      f,
      doc,
      embeddedAssetTable(assets, f.carriedAssets),
      writer: writer ?? f.writer ?? sidecarWriter(),
    );
  }

  /// 规范字节：紧凑 JSON，UTF-8
  static Uint8List toBytes(Map<String, Object?> json) =>
      Uint8List.fromList(utf8.encode(jsonEncode(json)));

  /// JSON 对象 → 文件模型。[pixels] 是资产表里能读出的栅格（`AssetStore.load` /
  /// [AssetStore.loadEmbedded]）。已知结构读不懂时抛 [FormatException]（整份读失败）；
  /// 列表里读不懂的项变成占位（[unknowns] 里记下路径和原因）
  static SidecarV2 decode(
    Map<String, Object?> json, {
    required Map<String, Uint8List> pixels,
    List<String>? unknowns,
  }) {
    final r = JsonReader(json);
    final schema = r.str('schema');
    if (schema != kSidecarSchema) throw FormatException('schema 不对：$schema');
    final version = r.integer('version');
    if (version != kSidecarV2Version) {
      throw FormatException('应为 v$kSidecarV2Version：v$version');
    }
    final writer = r.has('writer') ? RawJson(r.raw('writer')) : null;
    final source = sourceFrom(r.child('source'));
    final rating = r.integer('rating');
    final flagName = r.str('flag');
    final flag = ShotFlag.values.asNameMap()[flagName];
    if (flag == null) unknowns?.add('flag: 不认识的值 $flagName');
    final dec = DocumentDecoder(pixelsOf: (id) => pixels[id]);
    final docJson = r.raw('document');
    final doc = dec.document(docJson, source);
    unknowns?.addAll(dec.unknowns);

    // 资产表：活着的组件引用的在写入时重新生成；只被占位引用的条目原样带着
    final table = r.raw('assets');
    final live = liveAssetIds(doc);
    final carried = <String, Object?>{
      if (table is Map)
        for (final id in collectAssetRefs(docJson))
          if (!live.contains(id) && table.containsKey(id)) id: table[id],
    };
    return SidecarV2(
      document: doc,
      rating: rating,
      flag: flag ?? ShotFlag.none,
      unknownFlag: flag == null ? flagName : null,
      writer: writer,
      extras: r.extras(),
      carriedAssets: carried,
    );
  }

  // ── source ──

  static Map<String, Object?> sourceJson(SourceInfo s, [JsonExtras? extras]) {
    final x = extras ?? JsonExtras.empty;
    final o = s.orientation, d = s.decoder;
    return withExtras({
      'w': s.width,
      'h': s.height,
      'orientation': withExtras({
        'convention': o.convention,
        if (o.flip != null) 'flip': o.flip,
        if (o.exif != null) 'exif': o.exif,
      }, x.nestedOf('orientation')),
      'decoder': withExtras({
        'name': d.name,
        if (d.version != null) 'version': d.version,
        if (d.demosaic != null) 'demosaic': d.demosaic,
      }, x.nestedOf('decoder')),
    }, x);
  }

  static SourceInfo sourceFrom(JsonReader r) {
    final w = r.integer('w'), h = r.integer('h');
    if (w <= 0 || h <= 0) throw FormatException('source 尺寸无效：$w×$h');
    final o = r.child('orientation');
    final d = r.child('decoder');
    return SourceInfo(
      w,
      h,
      orientation: SourceOrientation.raw(
        o.str('convention'),
        flip: o.has('flip') ? o.integer('flip') : null,
        exif: o.has('exif') ? o.integer('exif') : null,
      ),
      decoder: SourceDecoder(
        d.str('name'),
        version: d.strOrNull('version'),
        demosaic: d.strOrNull('demosaic'),
      ),
    );
  }

  /// 文档里活着的栅格组件引用的资产 id（含快照里的）
  static Set<String> liveAssetIds(EditDocument d) {
    final out = <String>{};
    void locals(List<LocalAdjustment> ls) {
      for (final l in ls) {
        for (final c in l.components) {
          if (c is RasterComponent) out.add(c.asset.id);
        }
      }
    }

    locals(d.locals);
    for (final s in d.snapshots.values) {
      if (s is HistorySnapshot) locals(s.locals);
    }
    return out;
  }
}
