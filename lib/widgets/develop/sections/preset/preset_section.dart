import 'dart:io';
import '../../../../core/models/v1_document_interop.dart';
import 'dart:ui' as ui;

import 'package:easy_localization/easy_localization.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../render/thumbnail_renderer.dart';
import '../shared.dart';
import '../../../../core/theme/app_colors.dart';
import '../../../../core/theme/app_spacing.dart';
import '../../../../core/theme/app_typography.dart';
import '../../../../persistence/new_file.dart';
import '../../../../services/export/xmp_export.dart';
import '../../../../services/export/xmp_import.dart';
import '../../../../state/providers.dart';

class PresetBar extends ConsumerStatefulWidget {
  const PresetBar({super.key});

  @override
  ConsumerState<PresetBar> createState() => _PresetBarState();
}

class _PresetBarState extends ConsumerState<PresetBar> {
  final ScrollController _scrollController = ScrollController();

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final asyncList = ref.watch(presetNotifierProvider);
    final notifier = ref.read(presetNotifierProvider.notifier);

    return asyncList.when(
      loading: () => const SizedBox(height: 40),
      error: (e, _) => Text(tr('presetLoadFailed', namedArgs: {'error': '$e'})),
      data: (presets) => _buildBarData(context, ref, presets, notifier),
    );
  }

  Widget _buildBarData(
    BuildContext context,
    WidgetRef ref,
    List<Preset> presets,
    dynamic notifier,
  ) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.2),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Row(
        children: [
          const Icon(Icons.style, size: 16, color: AppColors.text2),
          const SizedBox(width: 8),
          Expanded(
            child: SizedBox(
              height: 28,
              child: ScrollConfiguration(
                behavior: ScrollConfiguration.of(context).copyWith(
                  dragDevices: {
                    PointerDeviceKind.mouse,
                    PointerDeviceKind.touch,
                    PointerDeviceKind.trackpad,
                  },
                ),
                child: Listener(
                  onPointerSignal: (signal) {
                    if (signal is PointerScrollEvent) {
                      final offset = signal.scrollDelta.dy;
                      final target = _scrollController.offset + offset;
                      _scrollController.jumpTo(
                        target.clamp(
                          0.0,
                          _scrollController.position.maxScrollExtent,
                        ),
                      );
                    }
                  },
                  child: ListView.separated(
                    controller: _scrollController,
                    scrollDirection: Axis.horizontal,
                    itemCount: presets.length,
                    separatorBuilder: (_, _) => const SizedBox(width: 6),
                    itemBuilder: (ctx, i) => PresetChip(
                      preset: presets[i],
                      onTap: () => notifier.apply(presets[i].id),
                    ),
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(width: 6),
          IconButton(
            icon: const Icon(Icons.add, size: 18),
            tooltip: tr("saveCurrentAsPreset"),
            onPressed: () => showSavePresetDialog(context, notifier),
            padding: EdgeInsets.zero,
            visualDensity: VisualDensity.compact,
            constraints: const BoxConstraints(minWidth: 44, minHeight: 44),
          ),
          IconButton(
            icon: const Icon(Icons.input, size: 18),
            tooltip: tr("xmpImport"),
            onPressed: () => importXmpPreset(context, ref),
            padding: EdgeInsets.zero,
            visualDensity: VisualDensity.compact,
            constraints: const BoxConstraints(minWidth: 44, minHeight: 44),
          ),
          IconButton(
            icon: const Icon(Icons.file_download_outlined, size: 18),
            tooltip: tr("exportPreset"),
            onPressed: () => exportXmpPreset(context, ref),
            padding: EdgeInsets.zero,
            visualDensity: VisualDensity.compact,
            constraints: const BoxConstraints(minWidth: 44, minHeight: 44),
          ),
        ],
      ),
    );
  }
}

/// Grid of presets: cards in two columns with buttons above.
class PresetGrid extends ConsumerWidget {
  const PresetGrid({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final asyncList = ref.watch(presetNotifierProvider);
    final notifier = ref.read(presetNotifierProvider.notifier);
    final thumbs = ref.watch(thumbnailRendererProvider).thumbs;
    final cacheNotifier = ref.read(thumbnailRendererProvider.notifier);
    // Thumbnails include the exposure and white balance of the photo: request them again when those
    // change after a drag or the image is replaced.
    ref.watch(documentProvider.select((s) => s.inTransaction ? null : s.doc?.develop));
    ref.watch(imageNotifierProvider.select((s) => s.value?.uiImage));

    return asyncList.when(
      loading: () => const Center(child: CircularProgressIndicator()),
      error: (e, _) => Center(child: Text('$e')),
      data: (presets) => _buildGridData(
        context,
        ref,
        presets,
        notifier,
        thumbs,
        cacheNotifier,
      ),
    );
  }

  Widget _buildGridData(
    BuildContext context,
    WidgetRef ref,
    List<Preset> presets,
    PresetNotifier notifier,
    Map<String, ui.Image> thumbs,
    ThumbnailRenderer cacheNotifier,
  ) {
    for (final p in presets) {
      cacheNotifier.request(p.id, p.applyTo);
    }

    return SingleChildScrollView(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const SectionLabel(title: SectionTags.preset),
          _buildGridActionButtons(context, ref, notifier),
          const SizedBox(height: 4),
          GridView.builder(
            shrinkWrap: true,
            physics: const NeverScrollableScrollPhysics(),
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
            gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: 2,
              mainAxisSpacing: 8,
              crossAxisSpacing: 8,
              childAspectRatio: 1.4,
            ),
            itemCount: presets.length,
            itemBuilder: (ctx, i) => _PresetCard(
              preset: presets[i],
              thumb: thumbs['preset:${presets[i].id}'],
              onTap: () => notifier.apply(presets[i].id),
              onOptions: presets[i].isBuiltin
                  ? null
                  : () => showPresetOptions(context, ref, presets[i]),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildGridActionButtons(
    BuildContext context,
    WidgetRef ref,
    PresetNotifier notifier,
  ) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 4),
      child: Row(
        children: [
          Expanded(
            child: OutlinedButton(
              style: OutlinedButton.styleFrom(
                visualDensity: VisualDensity.compact,
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                padding: const EdgeInsets.symmetric(horizontal: 6),
              ),
              onPressed: () => showSavePresetDialog(context, notifier),
              child: Text(
                tr("saveCurrentAsPreset"),
                style: AppTypography.caption,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ),
          const SizedBox(width: 4),
          Expanded(
            child: OutlinedButton(
              style: OutlinedButton.styleFrom(
                visualDensity: VisualDensity.compact,
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                padding: const EdgeInsets.symmetric(horizontal: 6),
              ),
              onPressed: () => importXmpPreset(context, ref),
              child: Text(
                tr("xmpImport"),
                style: AppTypography.caption,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ),
          const SizedBox(width: 4),
          Expanded(
            child: OutlinedButton(
              style: OutlinedButton.styleFrom(
                visualDensity: VisualDensity.compact,
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                padding: const EdgeInsets.symmetric(horizontal: 6),
              ),
              onPressed: () => exportXmpPreset(context, ref),
              child: Text(
                tr("exportPreset"),
                style: AppTypography.caption,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _PresetCard extends StatelessWidget {
  final Preset preset;
  final ui.Image? thumb;
  final VoidCallback onTap;

  /// Opens the options, after a long press or a right click.
  final VoidCallback? onOptions;
  const _PresetCard({
    required this.preset,
    this.thumb,
    required this.onTap,
    this.onOptions,
  });

  @override
  Widget build(BuildContext context) {
    // Neutral cards: no large areas of the accent color next to the preview.
    return Material(
      color: AppColors.inset,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppRadii.control),
        side: const BorderSide(color: AppColors.hairline),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        onLongPress: onOptions,
        onSecondaryTap: onOptions,
        child: Container(
          padding: const EdgeInsets.all(8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(child: _buildThumbnail()),
              const SizedBox(height: 5),
              _buildLabelRow(),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildThumbnail() {
    return ClipRRect(
      borderRadius: BorderRadius.circular(3),
      child: thumb != null
          ? RawImage(
              image: thumb,
              fit: BoxFit.cover,
              width: double.infinity,
              height: double.infinity,
            )
          : Container(
              width: double.infinity,
              color: Colors.black.withValues(alpha: 0.2),
              alignment: Alignment.center,
              child: const Icon(
                Icons.style,
                size: 20,
                color: AppColors.text3,
              ),
            ),
    );
  }

  Widget _buildLabelRow() {
    return Row(
      children: [
        Expanded(
          child: Text(
            preset.name,
            style: AppTypography.caption.copyWith(color: AppColors.text2),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ),
        if (preset.isBuiltin)
          const Icon(Icons.lock_outline, size: 11, color: AppColors.text3),
      ],
    );
  }
}

// ---- Shared ----
class PresetChip extends ConsumerWidget {
  final Preset preset;
  final VoidCallback onTap;
  const PresetChip({super.key, required this.preset, required this.onTap});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final onOptions = preset.isBuiltin ? null : () => showPresetOptions(context, ref, preset);
    return InkWell(
      onTap: onTap,
      onLongPress: onOptions,
      onSecondaryTap: onOptions,
      borderRadius: BorderRadius.circular(14),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: preset.isBuiltin ? AppColors.inset : AppColors.raised,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(
            color: preset.isBuiltin
                ? AppColors.hairline
                : AppColors.outline,
            width: 0.6,
          ),
        ),
        child: Text(
          preset.name,
          style: AppTypography.label.copyWith(color: AppColors.text),
        ),
      ),
    );
  }
}

Future<void> showSavePresetDialog(
  BuildContext ctx,
  PresetNotifier notifier,
) async {
  final controller = TextEditingController();
  // Save the edits of the photo as they are now: a tethered photo may arrive and become current
  // while the name is typed.
  final params = notifier.currentParams();
  try {
    final name = await showDialog<String>(
      context: ctx,
      builder: (_) => AlertDialog(
        title: Text(tr("saveCurrentAsPreset")),
        scrollable: true,
        content: TextField(
          controller: controller,
          autofocus: true,
          decoration: InputDecoration(hintText: tr("presetNameHint")),
          onSubmitted: (v) => Navigator.pop(ctx, v.trim()),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(tr("cancel")),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, controller.text.trim()),
            child: Text(tr("save")),
          ),
        ],
      ),
    );
    if (name == null) return;
    final result = await notifier.saveCurrentAs(name, params: params);
    if (!ctx.mounted) return;
    final cleaned = PresetNotifier.cleanName(name);
    switch (result) {
      case PresetNameResult.ok || PresetNameResult.empty:
        break;
      case PresetNameResult.reserved:
        _presetNameTaken(ctx, cleaned);
      case PresetNameResult.taken:
        if (await _confirmReplacePreset(ctx, cleaned)) {
          await notifier.saveCurrentAs(name, params: params, replace: true);
        }
    }
  } finally {
    WidgetsBinding.instance.addPostFrameCallback((_) => controller.dispose());
  }
}

Future<bool> _confirmReplacePreset(BuildContext ctx, String name) async =>
    await showDialog<bool>(
      context: ctx,
      builder: (ctx) => AlertDialog(
        title: Text(tr('presetReplaceTitle', args: [name])),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(tr('cancel')),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(tr('presetReplace')),
          ),
        ],
      ),
    ) ??
    false;

void _presetNameTaken(BuildContext ctx, String name) =>
    ScaffoldMessenger.of(ctx).showSnackBar(
      SnackBar(
        content: Text(tr('presetNameTaken', args: [name])),
        behavior: SnackBarBehavior.floating,
      ),
    );

Future<void> showPresetOptions(
  BuildContext ctx,
  WidgetRef ref,
  Preset preset,
) async {
  final action = await showModalBottomSheet<String>(
    context: ctx,
    builder: (_) => SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          ListTile(
            leading: const Icon(Icons.edit),
            title: Text(tr("rename")),
            onTap: () => Navigator.pop(ctx, 'rename'),
          ),
          ListTile(
            leading: const Icon(Icons.delete_outline, color: AppColors.error),
            title: Text(
              tr("delete"),
              style: const TextStyle(color: AppColors.error),
            ),
            onTap: () => Navigator.pop(ctx, 'delete'),
          ),
        ],
      ),
    ),
  );
  if (!ctx.mounted) return;
  if (action == 'delete') {
    final notifier = ref.read(presetNotifierProvider.notifier);
    if (await confirmDelete(ctx, title: tr('deletePreset'), name: preset.name)) {
      await notifier.delete(preset.id);
    }
  } else if (action == 'rename') {
    final controller = TextEditingController(text: preset.name);
    try {
      final newName = await showDialog<String>(
        context: ctx,
        builder: (_) => AlertDialog(
          title: Text(tr("rename")),
          scrollable: true,
          content: TextField(
            controller: controller,
            autofocus: true,
            textInputAction: TextInputAction.done,
            onSubmitted: (v) => Navigator.pop(ctx, v.trim()),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: Text(tr("cancel")),
            ),
            TextButton(
              onPressed: () => Navigator.pop(ctx, controller.text.trim()),
              child: Text(tr("confirm")),
            ),
          ],
        ),
      );
      if (newName == null) return;
      final result = await ref
          .read(presetNotifierProvider.notifier)
          .rename(preset.id, newName);
      if (!ctx.mounted) return;
      if (result == PresetNameResult.taken ||
          result == PresetNameResult.reserved) {
        _presetNameTaken(ctx, PresetNotifier.cleanName(newName));
      }
    } finally {
      WidgetsBinding.instance.addPostFrameCallback((_) => controller.dispose());
    }
  }
}

/// Writes an exported preset into [dir] and returns the file actually used.
@visibleForTesting
Future<File> saveExportedPreset(String dir, String xmp) => NewFile.create(
  dir: dir,
  base: 'e4pix_preset',
  extension: 'xmp',
  write: (file) => file.writeAsString(xmp),
);

bool _exportingXmp = false;
Future<void> exportXmpPreset(BuildContext ctx, WidgetRef ref) async {
  if (_exportingXmp) return;
  _exportingXmp = true;
  try {
    final doc = ref.read(documentProvider).doc;
    if (doc == null) return;
    final xmp = XmpExport.serialize(doc.v1Global);
    final dir = await FilePicker.getDirectoryPath(
      dialogTitle: tr("exportPreset"),
    );
    if (dir == null) return;
    final file = await saveExportedPreset(dir, xmp);
    if (ctx.mounted) {
      ScaffoldMessenger.of(ctx).showSnackBar(
        SnackBar(
          content: Text(tr('xmpExported', args: [file.path])),
          behavior: SnackBarBehavior.floating,
          duration: const Duration(seconds: 2),
        ),
      );
    }
  } finally {
    _exportingXmp = false;
  }
}

Future<void> importXmpPreset(BuildContext ctx, WidgetRef ref) async {
  final messenger = ScaffoldMessenger.of(ctx);
  final photo = ref.read(documentProvider).path;
  final result = await FilePicker.pickFiles(
    type: FileType.custom,
    allowedExtensions: ['xmp'],
  );
  if (result == null || result.files.isEmpty) return;
  final path = result.files.first.path;
  if (path == null) return;

  try {
    final content = await File(path).readAsString();
    final DocumentState(path: current, :doc) = ref.read(documentProvider);
    if (current != photo) {
      messenger.showSnackBar(SnackBar(content: Text(tr('photoChangedNotApplied'))));
      return;
    }
    if (doc == null) return;
    final (newParams, hit, whiteBalanceSkipped) = XmpImport.parse(content, doc.v1Global);
    if (hit.isEmpty) {
      messenger.showSnackBar(SnackBar(content: Text(tr(whiteBalanceSkipped ? 'xmpWhiteBalanceSkipped' : 'xmpNoFields'))));
      return;
    }
    ref
        .read(documentProvider.notifier)
        .applyV1Global((_) => newParams, labelKeys: const ['preset']);
    messenger.showSnackBar(
      SnackBar(
        content: Text(
          [
            tr('xmpImported', args: ['${hit.length}', hit.join(tr('listSeparator'))]),
            if (whiteBalanceSkipped) tr('xmpWhiteBalanceSkipped'),
          ].join('\n'),
        ),
        behavior: SnackBarBehavior.floating,
        duration: Duration(seconds: whiteBalanceSkipped ? 6 : 3),
      ),
    );
  } catch (e) {
    messenger.showSnackBar(
      SnackBar(content: Text(tr('xmpImportFailed', args: [e.toString()]))),
    );
  }
}
