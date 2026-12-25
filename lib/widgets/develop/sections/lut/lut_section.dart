import 'dart:async';
import 'dart:ui' as ui;

import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import '../../../../core/theme/app_colors.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:visibility_detector/visibility_detector.dart';

import '../../../../core/constants/lut_formats.dart';
import '../../../../core/theme/app_typography.dart';
import '../../../../render/cache/lut_texture_cache.dart';
import '../../../../render/thumbnail_renderer.dart';
import '../../../../services/lut/lut_library.dart';
import '../../../../state/providers.dart';
import '../../../../utils/debouncer.dart';
import '../shared.dart';

class LutSection extends ConsumerWidget {
  const LutSection({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final lut = ref.watch(lutNotifierProvider);
    final lutIntensity = ref.watch(
      documentProvider.select((s) => s.doc?.develop.lutIntensityA ?? 1.0),
    );
    final lutIntensityB = ref.watch(
      documentProvider.select((s) => s.doc?.develop.lutIntensityB ?? 1.0),
    );
    final library = ref.watch(lutLibraryNotifierProvider).value ?? const [];

    LutTextureCache.instance.protect(lut.nameA, lut.nameB);

    final thumbState = ref.watch(thumbnailRendererProvider);
    final thumbs = thumbState.thumbs;
    final rendering = thumbState.rendering;

    return SingleChildScrollView(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const SectionLabel(title: SectionTags.lut),
          const SizedBox(height: 4),
          _LutSlot(
            slot: 0,
            label: 'LUT A',
            lutName: lut.nameA,
            intensity: lutIntensity,
            library: library,
            thumbs: thumbs,
            rendering: rendering,
            onItemVisible: (entry) => ref
                .read(thumbnailRendererProvider.notifier)
                .requestWithLut(entry),
          ),
          const SizedBox(height: 10),
          _LutSlot(
            slot: 1,
            label: 'LUT B',
            lutName: lut.nameB,
            intensity: lutIntensityB,
            library: library,
            thumbs: thumbs,
            rendering: rendering,
            onItemVisible: (entry) => ref
                .read(thumbnailRendererProvider.notifier)
                .requestWithLut(entry),
          ),
        ],
      ),
    );
  }
}

class _LutSlot extends ConsumerStatefulWidget {
  final int slot;
  final String label;
  final String? lutName;
  final double intensity;
  final List<LutEntry> library;
  final Map<String, ui.Image> thumbs;
  final Set<String> rendering;
  final Function(LutEntry) onItemVisible;

  const _LutSlot({
    required this.slot,
    required this.label,
    required this.lutName,
    required this.intensity,
    required this.library,
    required this.thumbs,
    required this.rendering,
    required this.onItemVisible,
  });

  @override
  ConsumerState<_LutSlot> createState() => _LutSlotState();
}

class _LutSlotState extends ConsumerState<_LutSlot> {
  final MenuController _menuController = MenuController();

  LutEntry? _findSelected() {
    if (widget.lutName == null) return null;
    final target = _stripExt(widget.lutName!).toLowerCase();
    for (final e in widget.library) {
      if (e.name.toLowerCase() == target) return e;
    }
    return null;
  }

  static String _stripExt(String n) {
    final dot = n.lastIndexOf('.');
    return dot < 0 ? n : n.substring(0, dot);
  }

  bool get _isVlt =>
      widget.lutName != null && LutFormats.isVlt(widget.lutName!);

  @override
  Widget build(BuildContext context) {
    // 照片换了：开着的菜单关掉，选下去写的是换上来的那张
    ref.listen(documentProvider.select((s) => s.path), (_, _) => _menuController.close());
    final loaded = widget.lutName != null && widget.lutName!.isNotEmpty;
    final selected = _findSelected();
    final missing = loaded && selected == null;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _buildLabel(context),
        _buildSelectorRow(context, ref, selected, missing),
        if (missing) _buildMissingWarning(context),
        if (_isVlt) _buildVltHint(context),
        if (loaded) ...[
          const SizedBox(height: 4),
          _buildIntensitySlider(context),
        ],
      ],
    );
  }

  /// 写到 [path] 那张照片上，它已经不是当前照片时返回 false
  bool _writeLutName(DocumentNotifier docs, String? path, String name) => docs.applyTo(
    path,
    (d) => d.copyWith(
      develop: widget.slot == 0
          ? d.develop.copyWith(lutNameA: name)
          : d.develop.copyWith(lutNameB: name),
    ),
    labelKeys: const ['LUT'],
  );

  Future<void> _onSelect(LutEntry? entry) async {
    _menuController.close();
    final docs = ref.read(documentProvider.notifier), path = ref.read(documentProvider).path;
    if (entry != null) await LutTextureCache.instance.load(entry.name);
    _writeLutName(docs, path, entry?.name ?? '');
  }

  Future<void> _onImport() async {
    _menuController.close();
    final messenger = ScaffoldMessenger.of(context);
    final docs = ref.read(documentProvider.notifier), path = ref.read(documentProvider).path;
    final (imported: entries, :failed) = await ref
        .read(lutLibraryNotifierProvider.notifier)
        .importFromFiles();
    if (failed > 0) messenger.showSnackBar(SnackBar(content: Text(tr('LUTFailed'))));
    if (entries.isNotEmpty) {
      final first = entries.first;
      await LutTextureCache.instance.load(first.name);
      if (!_writeLutName(docs, path, first.name)) {
        messenger.showSnackBar(SnackBar(content: Text(tr('photoChangedNotApplied'))));
      }
      for (int i = 1; i < entries.length; i++) {
        LutTextureCache.instance.load(entries[i].name);
      }
    }
  }

  Future<void> _onDeleteEntry(LutEntry entry) async {
    final cur = ref.read(documentProvider).doc?.develop;
    final target = entry.name.toLowerCase();
    if (cur != null &&
        (cur.lutNameA.toLowerCase() == target ||
            cur.lutNameB.toLowerCase() == target)) {
      ref.read(documentProvider.notifier).apply(
        (d) => d.copyWith(
          develop: d.develop.copyWith(
            lutNameA: d.develop.lutNameA.toLowerCase() == target ? '' : null,
            lutNameB: d.develop.lutNameB.toLowerCase() == target ? '' : null,
          ),
        ),
        labelKeys: const ['LUT'],
      );
    }
    LutTextureCache.instance.invalidate(entry.name);
    await ref.read(lutLibraryNotifierProvider.notifier).delete(entry);
  }

  void _onIntensityChanged(double v) {
    ref.read(documentProvider.notifier).edit(
      (d) => d.copyWith(
        develop: widget.slot == 0
            ? d.develop.copyWith(lutIntensityA: v)
            : d.develop.copyWith(lutIntensityB: v),
      ),
      labelKeys: const ['LUT'],
    );
  }

  Widget _buildSelectorRow(
    BuildContext context,
    WidgetRef ref,
    LutEntry? selected,
    bool missing,
  ) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: Row(
        children: [
          Expanded(child: _buildMenuAnchor(selected, _onSelect)),
          if (selected != null)
            IconButton(
              icon: const Icon(Icons.delete_outline, size: 16),
              visualDensity: VisualDensity.compact,
              tooltip: tr("deleteCurrentLUT"),
              onPressed: () =>
                  _confirmDelete(context, ref, selected, _onDeleteEntry),
            ),
          IconButton(
            icon: const Icon(Icons.file_upload_outlined, size: 18),
            visualDensity: VisualDensity.compact,
            tooltip: tr("importCube"),
            onPressed: _onImport,
          ),
        ],
      ),
    );
  }

  Widget _buildIntensitySlider(BuildContext context) {
    return DevelopSliderTile(
      label: tr('intensity'),
      value: widget.intensity * 100,
      min: 0,
      max: 100,
      resetValue: 100,
      suffix: '%',
      onChanged: (v) => _onIntensityChanged(v / 100),
    );
  }

  Widget _buildLabel(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 2),
      child: Text(
        widget.label,
        style: AppTypography.caption.copyWith(
          fontWeight: FontWeight.w600,
          color: AppColors.text2,
        ),
      ),
    );
  }

  Widget _buildMenuAnchor(
    LutEntry? selected,
    Future<void> Function(LutEntry?) onSelect,
  ) {
    return MenuAnchor(
      controller: _menuController,
      style: MenuStyle(
        padding: WidgetStateProperty.all(EdgeInsets.zero),
        minimumSize: WidgetStateProperty.all(const Size(280, 0)),
        maximumSize: WidgetStateProperty.all(const Size(280, 360)),
      ),
      builder: (context, controller, child) {
        return InkWell(
          onTap: () =>
              controller.isOpen ? controller.close() : controller.open(),
          borderRadius: BorderRadius.circular(4),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    selected != null
                        ? selected.name
                        : (widget.library.isEmpty
                              ? tr("notImportedLUT")
                              : tr("notChosen")),
                    style: AppTypography.label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                const Icon(
                  Icons.arrow_drop_down,
                  size: 18,
                  color: AppColors.text3,
                ),
              ],
            ),
          ),
        );
      },
      menuChildren: widget.library.isEmpty
          ? [
              Padding(
                padding: const EdgeInsets.all(24.0),
                child: Center(
                  child: Text(
                    tr("notImportedLUT"),
                    style: AppTypography.label,
                  ),
                ),
              ),
            ]
          : [
              ListTile(
                dense: true,
                title: Text(
                  tr("notChosen"),
                  style: AppTypography.label.copyWith(
                    color: AppColors.text3,
                  ),
                ),
                onTap: () => onSelect(null),
              ),
              ...widget.library.map((entry) {
                return _LutMenuItem(
                  entry: entry,
                  thumb: widget.thumbs['lut:${entry.name}'],
                  isRendering: widget.rendering.contains(entry.name),
                  onSelect: () => onSelect(entry),
                  onVisible: () => widget.onItemVisible(entry),
                );
              }),
            ],
    );
  }

  Widget _buildMissingWarning(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 0),
      child: Row(
        children: [
          const Icon(
            Icons.error_outline,
            size: 13,
            color: AppColors.warning,
          ),
          const SizedBox(width: 5),
          Expanded(
            child: Text(
              tr('lutMissing', args: [widget.lutName!]),
              style: AppTypography.caption.copyWith(color: AppColors.warning),
              maxLines: 2,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildVltHint(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 2, 16, 0),
      child: Text(
        tr("lutVltHint"),
        style: AppTypography.caption.copyWith(color: AppColors.text2),
      ),
    );
  }

  Future<void> _confirmDelete(
    BuildContext ctx,
    WidgetRef ref,
    LutEntry entry,
    Future<void> Function(LutEntry) onDelete,
  ) async {
    final ok = await showDialog<bool>(
      context: ctx,
      builder: (_) => AlertDialog(
        title: Text(tr('deleteLUT')),
        content: Text(tr('confirmDeleteLUT', args: [entry.name])),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(tr("cancel")),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            style: TextButton.styleFrom(
              foregroundColor: AppColors.error,
            ),
            child: Text(tr("delete")),
          ),
        ],
      ),
    );
    if (ok == true) await onDelete(entry);
  }
}

class _LutMenuItem extends StatefulWidget {
  final LutEntry entry;
  final ui.Image? thumb;
  final bool isRendering;
  final VoidCallback onSelect;
  final VoidCallback onVisible;

  const _LutMenuItem({
    required this.entry,
    required this.thumb,
    required this.isRendering,
    required this.onSelect,
    required this.onVisible,
  });

  @override
  State<_LutMenuItem> createState() => _LutMenuItemState();
}

class _LutMenuItemState extends State<_LutMenuItem> {
  bool _isVisible = false;
  final _debouncer = Debouncer();

  @override
  void dispose() {
    _debouncer.dispose();
    super.dispose();
  }

  void _triggerVisible() {
    _debouncer.run(const Duration(milliseconds: 200), () {
      if (mounted && _isVisible) {
        widget.onVisible();
      }
    });
  }

  @override
  void didUpdateWidget(covariant _LutMenuItem oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.thumb != null && widget.thumb == null && _isVisible) {
      _triggerVisible();
    }
  }

  @override
  Widget build(BuildContext context) {
    return VisibilityDetector(
      key: Key('lut_menu_item_${widget.entry.name}'),
      onVisibilityChanged: (VisibilityInfo info) {
        if (!mounted) return;
        final visible = info.visibleFraction > 0;
        if (visible != _isVisible) {
          _isVisible = visible;
          if (!_isVisible) _debouncer.cancel();
        }
        if (_isVisible && widget.thumb == null && !widget.isRendering) {
          _triggerVisible();
        }
      },
      child: InkWell(
        onTap: widget.onSelect,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
          child: Row(
            children: [
              _buildThumbnail(),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  widget.entry.name,
                  style: AppTypography.label.copyWith(
                    color: AppColors.text,
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              const SizedBox(width: 6),
              _buildExtBadge(),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildThumbnail() {
    return ClipRRect(
      borderRadius: BorderRadius.circular(3),
      child: SizedBox(
        width: 40,
        height: 27,
        child: widget.thumb != null
            ? RawImage(image: widget.thumb, fit: BoxFit.cover)
            : Container(
                color: AppColors.hairline,
                child: widget.isRendering
                    ? const Padding(
                        padding: EdgeInsets.all(6),
                        child: CircularProgressIndicator(
                          strokeWidth: 1.5,
                          color: AppColors.text3,
                        ),
                      )
                    : null,
              ),
      ),
    );
  }

  Widget _buildExtBadge() {
    return Text(
      widget.entry.ext.toUpperCase(),
      style: AppTypography.caption.copyWith(
        fontFeatures: const [FontFeature.tabularFigures()],
        color: widget.entry.ext == 'vlt' ? AppColors.text2 : AppColors.text3,
      ),
    );
  }
}
