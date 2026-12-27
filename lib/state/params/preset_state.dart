import 'dart:convert';
import '../../core/models/v1_document_interop.dart';
import 'dart:io';

import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/models/adjustment_params.dart';
import '../../core/models/crop_params.dart';
import '../../persistence/atomic_file.dart';
import '../../render/export/export_template.dart';
import '../../services/app/assets_init.dart';
import '../../services/debug/error_log.dart';
import '../../services/debug/file_facts.dart';
import '../../services/export/xmp_export.dart';
import '../../services/export/xmp_import.dart';
import '../../utils/documents_folder.dart';
import '../providers.dart';

@immutable
class Preset {
  final String id;
  final String name;
  final AdjustmentParams params;
  final bool isBuiltin;

  /// "Original": resets all develop settings to [params], which are neutral. See [applyTo].
  final bool resetsAll;

  /// Groups of corrections set by the preset. Others keep the values of the photo.
  final Set<PhotoCorrection> corrections;

  const Preset({
    required this.id,
    required this.name,
    required this.params,
    this.isBuiltin = false,
    this.resetsAll = false,
    this.corrections = const {},
  });

  /// Applies the preset to [current].
  ///
  /// [resetsAll] ("Original") takes everything from [params] except geometry (crop, lens
  /// correction, perspective), local adjustments, retouch strokes (unknown ones too) and
  /// super-resolution, which sets the export size and is no develop setting.
  ///
  /// Other presets replace only the global settings an .xmp preset can express, as mapped by
  /// [XmpImport.parsePreset]. Missing ones become neutral, so presets do not add up. Exposure,
  /// white balance, sharpening and denoise correct a single photo and stay when the preset does not
  /// set that group ([corrections]). Of the curves only master and RGB change, of grain only the
  /// amount. Everything else stays.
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

/// Whether a preset name can be used.
enum PresetNameResult {
  ok,

  /// Empty after cleaning: treated as no input.
  empty,

  /// The name exists on disk.
  taken,

  /// The name of "Original", which cannot be replaced.
  reserved,
}

class PresetNotifier extends AsyncNotifier<List<Preset>> {
  String? _dir;
  static const _spKey = 'lightkiln_deleted_presets';
  static const _namespace = 'presets';
  static const _assetPrefix = 'assets/presets/';

  /// Names of the bundled presets, from the asset list, whoever wrote the file in the folder.
  Set<String> _bundled = const {};

  /// Bundled presets released by 2.10.1 and earlier, which kept no record: file name → sha256 with
  /// LF line ends.
  ///
  /// With this content a file was never edited, so an upgrade replaces it by the current one.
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

  /// Id of "Original", which is no file. Neither saving nor renaming may use it.
  static const _originId = 'origin';

  Future<String> get _presetsDir async {
    if (_dir != null) return _dir!;
    _dir = p.join((await documentsFolder()).path, 'presets');
    await Directory(_dir!).create(recursive: true);
    return _dir!;
  }

  @override
  Future<List<Preset>> build() async {
    final dir = await _presetsDir;
    // Release assets/presets/*.xmp to the user folder on first start and after an upgrade.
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

  /// Loads the .xmp files: own presets first, then bundled ones, each sorted by name.
  ///
  /// A renamed bundled preset counts as own, one replaced under the same name still as bundled.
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
      } catch (e, st) {
        debugPrint('[Presets] cannot read ${logName(file.path)}, ${brokenFile(file.path)}: ${describeError(e, st)}');
      }
    }
    presets.sort((a, b) {
      final bundled = _bundled.contains(a.id);
      return bundled == _bundled.contains(b.id) ? a.id.compareTo(b.id) : (bundled ? 1 : -1);
    });
    return presets;
  }

  // ---- Actions ----

  /// Turns a preset name into a valid file name. An empty result means no input.
  static String cleanName(String input) => ExportTemplate.sanitize(input);

  /// Global settings of the current photo.
  AdjustmentParams currentParams() => ref.read(documentProvider).doc?.v1Global ?? AdjustmentParams.neutral;

  /// Saves [params], or the settings of the current photo, as preset [name]. Does not overwrite an
  /// existing one without [replace].
  ///
  /// Checks the disk, not the list: Windows ignores case, and unreadable files are missing in the
  /// list.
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

  /// Renames a preset, but not to a name that exists. Changing only the case is allowed.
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
    // Do not release the bundled preset with the old name again after an upgrade.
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
    final raw = prefs.get(_spKey);
    if (raw == null) return {};
    try {
      return Set<String>.from(jsonDecode(raw as String) as List);
    } catch (_) {
      return {};
    }
  }

  /// Records that the user deleted or renamed [id], so that an upgrade does not bring it back.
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
