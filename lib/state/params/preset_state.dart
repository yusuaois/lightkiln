import 'dart:convert';
import '../../core/models/v1_document_interop.dart';
import 'dart:io';

import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/models/adjustment_params.dart';
import '../../core/models/crop_params.dart';
import '../../persistence/atomic_file.dart';
import '../../render/export/export_template.dart';
import '../../services/app/assets_init.dart';
import '../../services/export/xmp_export.dart';
import '../../services/export/xmp_import.dart';
import '../providers.dart';

@immutable
class Preset {
  final String id;
  final String name;
  final AdjustmentParams params;
  final bool isBuiltin;

  /// 「原图」：应用时把全部调色参数重置为 [params]（中性值），见 [applyTo]
  final bool resetsAll;

  /// 预设里写了的那几组修正；没写的，套用时保留照片现在的
  final Set<PhotoCorrection> corrections;

  const Preset({
    required this.id,
    required this.name,
    required this.params,
    this.isBuiltin = false,
    this.resetsAll = false,
    this.corrections = const {},
  });

  /// 把预设应用到 [current]。
  ///
  /// [resetsAll]（「原图」）：除了几何（裁剪、镜头校正、透视）、局部调整、
  /// 修饰笔画（画笔 marks，包括读不懂的）和超分设置，其余参数全部取 [params]。
  /// 超分决定导出尺寸、不属于调色，回到「没调过色」时不该被关掉。
  ///
  /// 普通预设：只替换 .xmp 预设能表达的全局参数，也就是 [XmpImport.parsePreset]
  /// 映射的字段（预设里没写的取中性值，预设之间不叠加）。
  /// 曝光、白平衡、锐化、降噪是对这一张照片的修正：预设没写的那一组（[corrections]）保留照片现在的。
  /// 曲线只换 master 和 RGB 通道，颗粒只换强度。
  /// 裁剪、局部调整、镜头校正、透视、画笔 marks（包括读不懂的）、LUT、
  /// 锐化蒙版、超分等其余编辑原样保留
  AdjustmentParams applyTo(AdjustmentParams current) {
    if (resetsAll) {
      return params.copyWith(
        crop: current.crop,
        lensCorrection: current.lensCorrection,
        perspective: current.perspective,
        locals: current.locals,
        brushMarks: current.brushMarks,
        unknownBrushMarks: current.unknownBrushMarks,
        srEnabled: current.srEnabled,
        srScale: current.srScale,
      );
    }
    AdjustmentParams from(PhotoCorrection group) => corrections.contains(group) ? params : current;
    final whiteBalance = from(PhotoCorrection.whiteBalance);
    final sharpen = from(PhotoCorrection.sharpen);
    final denoise = from(PhotoCorrection.denoise);
    return current.copyWith(
      exposure: from(PhotoCorrection.exposure).exposure,
      temperature: whiteBalance.temperature,
      tint: whiteBalance.tint,
      contrast: params.contrast,
      highlights: params.highlights,
      shadows: params.shadows,
      whites: params.whites,
      blacks: params.blacks,
      saturation: params.saturation,
      vibrance: params.vibrance,
      sharpenAmount: sharpen.sharpenAmount,
      sharpenRadius: sharpen.sharpenRadius,
      denoiseLuma: denoise.denoiseLuma,
      denoiseColor: denoise.denoiseColor,
      hsl: params.hsl,
      curves: current.curves.copyWith(
        master: params.curves.master,
        red: params.curves.red,
        green: params.curves.green,
        blue: params.curves.blue,
      ),
      grain: current.grain.copyWith(amount: params.grain.amount),
    );
  }
}

/// 保存、改名用的名字行不行
enum PresetNameResult {
  ok,

  /// 清理完是空的：当作没有输入
  empty,

  /// 磁盘上已经有这个名字
  taken,

  /// 「原图」占着的名字，不能替换
  reserved,
}

class PresetNotifier extends AsyncNotifier<List<Preset>> {
  String? _dir;
  static const _spKey = 'e4pix_deleted_presets';
  static const _namespace = 'presets';
  static const _assetPrefix = 'assets/presets/';

  /// 自带的预设的名字：照打包的清单，不看目录里的文件是不是我们放的
  Set<String> _bundled = const {};

  /// 2.10.1 和更早的版本放下的自带预设（那时不记放下过什么）：文件名 → sha256，换行按 LF 算。
  /// 内容还是这样的就是没有人改过，升级时换成现在自带的
  static const _releasedBeforeRecords = {
    'Bright Food.xmp': '873d339ff5bc2ece270e7bb782001f4fa3c9df4f5bd99292cfab89958ee539dd',
    'Cinematic Teal Orange.xmp': 'fb623074e3013a2d6c90443e863dec242d145876986022a5618ca57e0c95d506',
    'Clean Portrait.xmp': 'e72af8ddc2f8600b87086b81c5b337f245165aa0464de7ec303dc40c5a5655db',
    'Fuji Classic Chrome.xmp': '7958390fdc1745b6ebda81b841f96f0553e724f0ce202887e118d4d82f5c8a6b',
    'Kodak Portra 400.xmp': '4826869aaf079500f5da9553c498b7103bb0874058ee13251d10a1ab9455b9da',
    'Kodak Tri-X 400.xmp': '4b26cb8a7204e5c00e3f5289468d3fcc95acad6986a4048dbcd84c34622017e4',
    'Moody Landscape.xmp': '45e57c3b34a3b6591c99faf0e120f55a4631b3ed1f8f32dcd70acd736081d316',
    'Vintage Warm.xmp': '73edeb4885d678ea8d34df5f803dcaa76462ace626b8ffab0bbf95894aa41464',
  };

  /// 「原图」的 id：不是文件，保存、改名都不能用它
  static const _originId = 'origin';

  Future<String> get _presetsDir async {
    if (_dir != null) return _dir!;
    final appDir = await getApplicationDocumentsDirectory();
    _dir = p.join(appDir.path, 'presets');
    await Directory(_dir!).create(recursive: true);
    return _dir!;
  }

  @override
  Future<List<Preset>> build() async {
    final dir = await _presetsDir;
    // 首次启动或升级时将 assets/presets/*.xmp 释放到用户目录
    final deleted = await _loadDeleted();
    await AssetsInit.releaseIfNeeded(
      namespace: _namespace,
      assetPrefix: _assetPrefix,
      fileExtension: '.xmp',
      targetDirPath: dir,
      owner: AssetsOwner.user,
      deletedBasenames: deleted,
      releasedBeforeRecords: _releasedBeforeRecords,
    );
    _bundled = await AssetsInit.bundledBasenames(assetPrefix: _assetPrefix, fileExtension: '.xmp');
    return _load(dir);
  }

  Future<List<Preset>> _load(String dir) async => [
    Preset(
      id: _originId,
      name: tr("origin"),
      params: AdjustmentParams.neutral,
      isBuiltin: true,
      resetsAll: true,
    ),
    ...await _loadFromDir(dir),
  ];

  /// 从用户目录加载 .xmp：自己的在前，自带的在后，各自按名字排。
  /// 改了名的自带预设算自己的；用同名换掉的还算自带的
  Future<List<Preset>> _loadFromDir(String dir) async {
    final presets = <Preset>[];
    final entries = Directory(dir).listSync().whereType<File>();
    for (final file in entries) {
      if (!file.path.endsWith('.xmp')) continue;
      try {
        final id = p.basenameWithoutExtension(file.path);
        final content = await file.readAsString();
        final (params, corrections) = XmpImport.parsePreset(content);
        presets.add(Preset(id: id, name: id, params: params, corrections: corrections));
      } catch (_) {}
    }
    presets.sort((a, b) {
      final bundled = _bundled.contains(a.id);
      return bundled == _bundled.contains(b.id) ? a.id.compareTo(b.id) : (bundled ? 1 : -1);
    });
    return presets;
  }

  // ── 操作 ──

  /// 用户输入的预设名 → 能当文件名的名字；空的就是没有输入
  static String cleanName(String input) => ExportTemplate.sanitize(input);

  /// 当前照片现在的全局参数
  AdjustmentParams currentParams() => ref.read(documentProvider).doc?.v1Global ?? AdjustmentParams.neutral;

  /// 把 [params]（不给就是当前照片现在的调整）存成预设 [name]。已经有这个名字时不写，除非 [replace]。
  /// 有没有看磁盘，不看列表：Windows 不分大小写，读不出来的文件也不在列表里
  Future<PresetNameResult> saveCurrentAs(String name, {AdjustmentParams? params, bool replace = false}) async {
    final current = params ?? currentParams();
    name = cleanName(name);
    if (name.isEmpty) return PresetNameResult.empty;
    if (name == _originId) return PresetNameResult.reserved;
    final dir = await _presetsDir;
    final path = p.join(dir, '$name.xmp');
    if (!replace && await FileSystemEntity.type(path) != FileSystemEntityType.notFound) {
      return PresetNameResult.taken;
    }
    final clean = current.copyWith(crop: CropParams.identity, locals: const []);
    final xmp = XmpExport.serialize(clean);
    await AtomicFile.writeBytes(path, utf8.encode(xmp));
    await future;
    state = AsyncData(await _load(dir));
    return PresetNameResult.ok;
  }

  /// 改名。新名字已经有了就不改；只改大小写的照常改
  Future<PresetNameResult> rename(String oldId, String newName) async {
    newName = cleanName(newName);
    if (newName.isEmpty) return PresetNameResult.empty;
    if (oldId == _originId || newName == _originId) return PresetNameResult.reserved;
    if (newName == oldId) return PresetNameResult.ok;
    final dir = await _presetsDir;
    final oldPath = p.join(dir, '$oldId.xmp');
    final newPath = p.join(dir, '$newName.xmp');
    if (await FileSystemEntity.type(newPath) != FileSystemEntityType.notFound &&
        !await FileSystemEntity.identical(oldPath, newPath)) {
      return PresetNameResult.taken;
    }
    await File(oldPath).rename(newPath);
    // 旧名字的那个自带预设，升级时不再放一份
    await _addDeleted(oldId);
    await future;
    state = AsyncData(await _load(dir));
    return PresetNameResult.ok;
  }

  Future<void> delete(String id) async {
    if (id == _originId) return;
    final dir = await _presetsDir;
    try {
      await File(p.join(dir, '$id.xmp')).delete();
    } catch (_) {}
    await _addDeleted(id);
    final list = await future;
    state = AsyncData(list.where((p) => p.id != id).toList());
  }

  Future<Set<String>> _loadDeleted() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_spKey);
    if (raw == null) return {};
    try {
      return Set<String>.from(jsonDecode(raw) as List);
    } catch (_) {
      return {};
    }
  }

  /// [id] 被用户删掉或者改了名：升级时不再放回来
  Future<void> _addDeleted(String id) async {
    final set = await _loadDeleted();
    set.add(id);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_spKey, jsonEncode(set.toList()));
    await AssetsInit.forget(namespace: _namespace, filename: '$id.xmp');
  }

  void apply(String id) {
    final list = state.value;
    if (list == null) return;
    final preset = list.where((p) => p.id == id).firstOrNull;
    if (preset == null) return;
    ref
        .read(documentProvider.notifier)
        .applyV1Global(preset.applyTo, labelKeys: const ['preset']);
  }
}

final presetNotifierProvider =
    AsyncNotifierProvider<PresetNotifier, List<Preset>>(PresetNotifier.new);

extension _FirstOrNull<E> on Iterable<E> {
  E? get firstOrNull {
    final it = iterator;
    return it.moveNext() ? it.current : null;
  }
}
