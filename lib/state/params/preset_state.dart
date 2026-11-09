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

  const Preset({
    required this.id,
    required this.name,
    required this.params,
    this.isBuiltin = false,
    this.resetsAll = false,
  });

  /// 把预设应用到 [current]。
  ///
  /// [resetsAll]（「原图」）：除了几何（裁剪、镜头校正、透视）、局部调整、
  /// 修饰笔画（画笔 marks，包括读不懂的）和超分设置，其余参数全部取 [params]。
  /// 超分决定导出尺寸、不属于调色，回到「没调过色」时不该被关掉。
  ///
  /// 普通预设：只替换 .xmp 预设能表达的全局参数，也就是 [XmpImport.parse]
  /// 映射的字段（预设里没写的取中性值，预设之间不叠加）。
  /// 曲线只换 master 和 RGB 通道，颗粒只换强度。
  /// 裁剪、局部调整、镜头校正、透视、画笔 marks（包括读不懂的）、LUT、
  /// 锐化蒙版、超分等其余编辑原样保留
  AdjustmentParams applyTo(AdjustmentParams current) => resetsAll
      ? params.copyWith(
          crop: current.crop,
          lensCorrection: current.lensCorrection,
          perspective: current.perspective,
          locals: current.locals,
          brushMarks: current.brushMarks,
          unknownBrushMarks: current.unknownBrushMarks,
          srEnabled: current.srEnabled,
          srScale: current.srScale,
        )
      : current.copyWith(
          exposure: params.exposure,
          temperature: params.temperature,
          tint: params.tint,
          contrast: params.contrast,
          highlights: params.highlights,
          shadows: params.shadows,
          whites: params.whites,
          blacks: params.blacks,
          saturation: params.saturation,
          vibrance: params.vibrance,
          sharpenAmount: params.sharpenAmount,
          sharpenRadius: params.sharpenRadius,
          denoiseLuma: params.denoiseLuma,
          denoiseColor: params.denoiseColor,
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

class PresetNotifier extends AsyncNotifier<List<Preset>> {
  String? _dir;
  static const _spKey = 'e4pix_deleted_presets';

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
      namespace: 'presets',
      assetPrefix: 'assets/presets/',
      fileExtension: '.xmp',
      targetDirPath: dir,
      deletedBasenames: deleted,
    );
    return [
      Preset(
        id: 'origin',
        name: tr("origin"),
        params: AdjustmentParams.neutral,
        isBuiltin: true,
        resetsAll: true,
      ),
      ...await _loadFromDir(dir),
    ];
  }

  /// 从用户目录加载 .xmp
  Future<List<Preset>> _loadFromDir(String dir) async {
    final presets = <Preset>[];
    final entries = Directory(dir).listSync().whereType<File>();
    for (final file in entries) {
      if (!file.path.endsWith('.xmp')) continue;
      try {
        final id = p.basenameWithoutExtension(file.path);
        final content = await file.readAsString();
        final (params, _) = XmpImport.parse(content, AdjustmentParams.neutral);
        presets.add(Preset(id: id, name: id, params: params));
      } catch (_) {}
    }
    presets.sort((a, b) => a.id.compareTo(b.id));
    return presets;
  }

  // ── 操作 ──

  Future<void> saveCurrentAs(String name) async {
    final dir = await _presetsDir;
    final current =
        ref.read(documentProvider).doc?.v1Global ?? AdjustmentParams.neutral;
    final clean = current.copyWith(crop: CropParams.identity, locals: const []);
    final xmp = XmpExport.serialize(clean);
    await File(p.join(dir, '$name.xmp')).writeAsString(xmp);
    final list = await future;
    state = AsyncData([...list, Preset(id: name, name: name, params: clean)]);
  }

  Future<void> rename(String oldId, String newName) async {
    if (oldId == 'origin') return;
    final dir = await _presetsDir;
    await File(p.join(dir, '$oldId.xmp')).rename(p.join(dir, '$newName.xmp'));
    final list = await future;
    state = AsyncData([
      for (final p in list)
        if (p.id == oldId)
          Preset(id: newName, name: newName, params: p.params)
        else
          p,
    ]);
  }

  Future<void> delete(String id) async {
    if (id == 'origin') return;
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

  Future<void> _addDeleted(String id) async {
    final set = await _loadDeleted();
    set.add(id);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_spKey, jsonEncode(set.toList()));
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
