import 'dart:convert';
import 'dart:typed_data';

import '../../core/document/document.dart';
import '../../core/models/tethered_shot.dart';
import '../../core/registry/json_support.dart';
import '../asset_store.dart';
import 'document_codec.dart';

/// Schema version of v2 sidecars.
const kSidecarV2Version = 2;
const kSidecarSchema = 'e4pix.sidecar';

/// A v2 sidecar: document, rating, flag, unknown top-level keys and carried assets.
final class SidecarV2 {
  final EditDocument document;
  final int rating;
  final ShotFlag flag;

  /// A flag value this version does not know. [flag] is then none, and this is written back until
  /// the user sets a flag.
  final String? unknownFlag;

  /// Who wrote the file and when, as read. The caller replaces it when writing.
  final RawJson? writer;

  /// Unknown top-level keys, including those in `source` (see [JsonExtras.nested]).
  final JsonExtras extras;

  /// Asset entries referenced only by `Unknown*` placeholders. Written back verbatim, not cleaned
  /// up as orphans.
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

  /// Whether there is nothing to save: no edits, rating, flag or unknown data. Writing then deletes
  /// the sidecar.
  bool get isDefault =>
      rating == 0 &&
      flag == ShotFlag.none &&
      unknownFlag == null &&
      extras.isEmpty &&
      carriedAssets.isEmpty &&
      isDefaultDocument(document);

  /// Whether the document holds nothing to save, unknown data included. True when there is no
  /// document.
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

/// The `writer` entry of a file.
RawJson sidecarWriter({String app = 'Lightkiln', DateTime? at}) => RawJson({
  'app': app,
  'at': (at ?? DateTime.now()).toUtc().toIso8601String(),
});

/// Encodes and decodes whole v2 sidecars. Pure functions that also work in isolates.
abstract final class SidecarV2Codec {
  /// Encodes the document part and collects its assets. The asset table is not made yet.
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

  /// Assembles the file. [assetTable] comes from [embeddedAssetTable] or `AssetStore.store`.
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

  /// Asset table with everything embedded: new assets in the order of first use, then the carried
  /// ones.
  static Map<String, Object?> embeddedAssetTable(
    Map<String, MaskAsset> assets,
    Map<String, Object?> carried,
  ) => {
    for (final a in assets.values) a.id: AssetStore.embeddedEntry(a),
    for (final e in carried.entries)
      if (!assets.containsKey(e.key)) e.key: e.value,
  };

  /// Encodes the whole file with embedded assets, for migrations and tests.
  static Map<String, Object?> encodeEmbedded(SidecarV2 f, {RawJson? writer}) {
    final (doc, assets) = encodeDocument(f);
    return assemble(
      f,
      doc,
      embeddedAssetTable(assets, f.carriedAssets),
      writer: writer ?? f.writer ?? sidecarWriter(),
    );
  }

  /// Canonical bytes: compact JSON in UTF-8.
  static Uint8List toBytes(Map<String, Object?> json) =>
      Uint8List.fromList(utf8.encode(jsonEncode(json)));

  /// Decodes a JSON object.
  ///
  /// [pixels] are the rasters that could be read (`AssetStore.load`, [AssetStore.loadEmbedded]). An
  /// unreadable known structure throws [FormatException]; unreadable list items become
  /// placeholders, listed in [unknowns] with path and reason.
  static SidecarV2 decode(
    Map<String, Object?> json, {
    required Map<String, Uint8List> pixels,
    List<String>? unknowns,
  }) {
    final r = JsonReader(json);
    final schema = r.str('schema');
    if (schema != kSidecarSchema) throw FormatException('wrong schema: $schema');
    final version = r.integer('version');
    if (version != kSidecarV2Version) {
      throw FormatException('expected v$kSidecarV2Version, found v$version');
    }
    final writer = r.has('writer') ? RawJson(r.raw('writer')) : null;
    final source = sourceFrom(r.child('source'));
    final rating = r.integer('rating');
    final flagName = r.str('flag');
    final flag = ShotFlag.values.asNameMap()[flagName];
    if (flag == null) unknowns?.add('flag: unknown value $flagName');
    final dec = DocumentDecoder(pixelsOf: (id) => pixels[id]);
    final docJson = r.raw('document');
    final doc = dec.document(docJson, source);
    unknowns?.addAll(dec.unknowns);

    // Entries of live components are made again when writing. Those used only by placeholders are
    // carried over.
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
    if (w <= 0 || h <= 0) throw FormatException('invalid source size: $w×$h');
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

  /// Asset ids of all live raster components, including those in snapshots.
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
