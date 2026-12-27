import 'dart:math' as math;

import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import '../../../../core/theme/app_colors.dart';
import '../../../../core/theme/app_spacing.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/models/watermark_config.dart';
import '../../../../core/theme/app_typography.dart';
import '../../../../services/watermark/watermark_asset_manager.dart';
import '../../../../state/providers.dart';
import 'package:flex_color_picker/flex_color_picker.dart';
import '../shared.dart';

/// A change made by a control. It gets the current configuration, because after a slow frame several
/// can arrive before the controls are built again.
typedef _ConfigEdit = WatermarkConfig Function(WatermarkConfig cfg);

class WatermarkSection extends ConsumerWidget {
  const WatermarkSection({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final cfg = ref.watch(watermarkConfigProvider);
    final notifier = ref.read(watermarkConfigProvider.notifier);
    void set(_ConfigEdit edit) => notifier.set(edit(ref.read(watermarkConfigProvider)));

    return SingleChildScrollView(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const SectionLabel(title: SectionTags.watermark),
          SwitchTile.tile(
            label: tr('watermarkEnable'),
            value: cfg.enabled,
            onChanged: (v) => set((cfg) => cfg.copyWith(enabled: v)),
          ),
          if (cfg.enabled) ...[
            const SizedBox(height: 4),
            _buildBackgroundSection(context, cfg, set),
            const SizedBox(height: 8),
            _buildLayoutSection(cfg, set),
            const SizedBox(height: 8),
            _buildTextureSection(cfg, set),
            const SizedBox(height: 8),
            _buildInfoPositionSection(cfg, set),
            const SizedBox(height: 8),
            _buildLogoSection(cfg, set),
            const SizedBox(height: 8),
            _buildColorModeSection(cfg, set),
            const SizedBox(height: 8),
            _buildExifSection(context, cfg, set),
            const SizedBox(height: 12),
            _buildResetButton(() => notifier.set(const WatermarkConfig())),
            const SizedBox(height: 24),
          ] else
            _buildDisabledHint(),
        ],
      ),
    );
  }

  Widget _buildDisabledHint() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
      child: Text(
        tr('watermarkDisabledHint'),
        style: AppTypography.label.copyWith(color: AppColors.text3),
      ),
    );
  }

  Widget _buildBackgroundSection(
    BuildContext context,
    WatermarkConfig cfg,
    void Function(_ConfigEdit) set,
  ) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SectionLabel(title: SectionTags.watermarkBackground),
        _DropdownTile<BackgroundType>(
          label: tr('watermarkBackgroundType'),
          value: cfg.backgroundType,
          items: [
            DropdownMenuItem(
              value: BackgroundType.blurredOriginal,
              child: _DropLabel(tr('watermarkBgBlurred')),
            ),
            DropdownMenuItem(
              value: BackgroundType.solidColor,
              child: _DropLabel(tr('watermarkBgSolid')),
            ),
            DropdownMenuItem(
              value: BackgroundType.image,
              child: _DropLabel(tr('watermarkBgCustomImage')),
            ),
          ],
          onChanged: (v) =>
              v != null ? set((cfg) => cfg.copyWith(backgroundType: v)) : null,
        ),
        if (cfg.backgroundType == BackgroundType.solidColor)
          _ColorTile(
            label: tr('watermarkBgColor'),
            color: cfg.backgroundColor,
            onChanged: (c) => set((cfg) => cfg.copyWith(backgroundColor: c)),
          ),
        if (cfg.backgroundType == BackgroundType.image) ...[
          const SizedBox(height: 6),
          _ImportTile(
            label: tr('watermarkImportImage'),
            currentFile: cfg.customBackgroundPath,
            onImport: () async {
              final name = await WatermarkAssetManager.pickAndSaveCustomImage(tr('watermarkImportImage'));
              if (name != null) {
                set((cfg) => cfg.copyWith(customBackgroundPath: name));
              }
            },
            onClear: () => set((cfg) => cfg.copyWith(clearCustomBg: true)),
          ),
        ],
        _DropdownTile<CanvasAspectRatio>(
          label: tr('watermarkCanvasRatio'),
          value: cfg.canvasAspectRatio,
          items: CanvasAspectRatio.values.map((r) {
            return DropdownMenuItem(
              value: r,
              child: _DropLabel(r.displayLabel),
            );
          }).toList(),
          onChanged: (v) =>
              v != null ? set((cfg) => cfg.copyWith(canvasAspectRatio: v)) : null,
        ),
      ],
    );
  }

  Widget _buildLayoutSection(
    WatermarkConfig cfg,
    void Function(_ConfigEdit) set,
  ) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SectionLabel(title: SectionTags.watermarkLayout),
        DevelopSliderTile(
          label: tr('watermarkBlur'),
          value: cfg.blurRadius,
          min: 0,
          max: 100,
          suffix: ' px',
          onChanged: (v) => set((cfg) => cfg.copyWith(blurRadius: v)),
        ),
        DevelopSliderTile(
          label: tr('watermarkBorderWidth'),
          value: cfg.borderWidth,
          min: 20,
          max: 200,
          suffix: ' px',
          onChanged: (v) => set((cfg) => cfg.copyWith(borderWidth: v)),
        ),
        DevelopSliderTile(
          label: tr('watermarkImageScale'),
          value: cfg.imageScale * 100,
          min: 0,
          max: 100,
          suffix: '%',
          onChanged: (v) => set((cfg) => cfg.copyWith(imageScale: v / 100)),
        ),
      ],
    );
  }

  Widget _buildTextureSection(
    WatermarkConfig cfg,
    void Function(_ConfigEdit) set,
  ) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SectionLabel(title: SectionTags.watermarkTexture),
        DevelopSliderTile(
          label: tr('watermarkCornerRadius'),
          value: cfg.cornerRadius,
          min: 0,
          max: 100,
          suffix: ' px',
          onChanged: (v) => set((cfg) => cfg.copyWith(cornerRadius: v)),
        ),
        DevelopSliderTile(
          label: tr('watermarkShadowIntensity'),
          value: cfg.shadowIntensity * 100,
          min: 0,
          max: 100,
          suffix: '%',
          resetValue: 35,
          onChanged: (v) => set((cfg) => cfg.copyWith(shadowIntensity: v / 100)),
        ),
      ],
    );
  }

  Widget _buildInfoPositionSection(
    WatermarkConfig cfg,
    void Function(_ConfigEdit) set,
  ) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SectionLabel(title: SectionTags.watermarkInfoPosition),
        _DropdownTile<InfoPlacement>(
          label: tr('watermarkInfoPlacement'),
          value: cfg.infoPlacement,
          items: [
            DropdownMenuItem(
              value: InfoPlacement.above,
              child: _DropLabel(tr('watermarkInfoAbove')),
            ),
            DropdownMenuItem(
              value: InfoPlacement.below,
              child: _DropLabel(tr('watermarkInfoBelow')),
            ),
            DropdownMenuItem(
              value: InfoPlacement.overlayTopLeft,
              child: _DropLabel(tr('watermarkInfoOverlayTL')),
            ),
            DropdownMenuItem(
              value: InfoPlacement.overlayTopRight,
              child: _DropLabel(tr('watermarkInfoOverlayTR')),
            ),
            DropdownMenuItem(
              value: InfoPlacement.overlayBottomLeft,
              child: _DropLabel(tr('watermarkInfoOverlayBL')),
            ),
            DropdownMenuItem(
              value: InfoPlacement.overlayBottomRight,
              child: _DropLabel(tr('watermarkInfoOverlayBR')),
            ),
          ],
          onChanged: (v) =>
              v != null ? set((cfg) => cfg.copyWith(infoPlacement: v)) : null,
        ),
      ],
    );
  }

  Widget _buildLogoSection(
    WatermarkConfig cfg,
    void Function(_ConfigEdit) set,
  ) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SectionLabel(title: SectionTags.watermarkLogo),
        _DropdownTile<LogoSource>(
          label: tr('watermarkLogoSource'),
          value: cfg.logoSource,
          items: [
            DropdownMenuItem(
              value: LogoSource.builtin,
              child: _DropLabel(tr('watermarkLogoBuiltin')),
            ),
            DropdownMenuItem(
              value: LogoSource.custom,
              child: _DropLabel(tr('watermarkLogoCustom')),
            ),
          ],
          onChanged: (v) => v != null ? set((cfg) => cfg.copyWith(logoSource: v)) : null,
        ),
        if (cfg.logoSource == LogoSource.builtin) ...[
          _DropdownTile<String>(
            label: tr('watermarkLogoBrand'),
            value: cfg.logoBrand,
            items: [
              DropdownMenuItem<String>(
                value: null,
                child: _DropLabel(tr('watermarkLogoNone')),
              ),
              ...kAvailableLogoBrands.map(
                (b) => DropdownMenuItem<String>(
                  value: b,
                  child: _DropLabel(b[0].toUpperCase() + b.substring(1)),
                ),
              ),
            ],
            onChanged: (v) =>
                set((cfg) => cfg.copyWith(logoBrand: v, clearLogoBrand: v == null)),
          ),
        ],
        if (cfg.logoSource == LogoSource.custom)
          _ImportTile(
            label: tr('watermarkImportLogo'),
            currentFile: cfg.customLogoPath,
            onImport: () async {
              final name = await WatermarkAssetManager.pickAndSaveCustomImage(tr('watermarkImportLogo'));
              if (name != null) {
                set((cfg) => cfg.copyWith(customLogoPath: name));
              }
            },
            onClear: () => set((cfg) => cfg.copyWith(clearCustomLogo: true)),
          ),
        if ((cfg.logoSource == LogoSource.builtin && cfg.logoBrand != null) ||
            (cfg.logoSource == LogoSource.custom &&
                cfg.customLogoPath != null)) ...[
          DevelopSliderTile(
            label: tr('watermarkLogoSize'),
            value: cfg.logoSize * 100,
            min: 10,
            max: 100,
            suffix: '%',
            onChanged: (v) => set((cfg) => cfg.copyWith(logoSize: v / 100)),
          ),
          DevelopSliderTile(
            label: tr('watermarkLogoOpacity'),
            value: cfg.logoOpacity * 100,
            min: 0,
            max: 100,
            suffix: '%',
            onChanged: (v) => set((cfg) => cfg.copyWith(logoOpacity: v / 100)),
          ),
        ],
      ],
    );
  }

  Widget _buildColorModeSection(
    WatermarkConfig cfg,
    void Function(_ConfigEdit) set,
  ) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SectionLabel(title: SectionTags.watermarkColorMode),
        _SegmentedTile<WatermarkColorMode>(
          label: tr('watermarkColorMode'),
          value: cfg.colorMode,
          items: [
            _SegItem(
              value: WatermarkColorMode.light,
              label: tr('watermarkColorLight'),
            ),
            _SegItem(
              value: WatermarkColorMode.dark,
              label: tr('watermarkColorDark'),
            ),
          ],
          onChanged: (v) => set((cfg) => cfg.copyWith(colorMode: v)),
        ),
      ],
    );
  }

  Widget _buildExifSection(
    BuildContext context,
    WatermarkConfig cfg,
    void Function(_ConfigEdit) set,
  ) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SectionLabel(title: SectionTags.watermarkExifText),
        SwitchTile.tile(
          label: tr('watermarkShowExif'),
          value: cfg.showExif,
          onChanged: (v) => set((cfg) => cfg.copyWith(showExif: v)),
        ),
        if (cfg.showExif) ...[
          _SegmentedTile<ExifMode>(
            label: tr('watermarkExifMode'),
            value: cfg.exifMode,
            items: [
              _SegItem(
                value: ExifMode.auto,
                label: tr('watermarkExifModeAuto'),
              ),
              _SegItem(
                value: ExifMode.custom,
                label: tr('watermarkExifModeCustom'),
              ),
            ],
            onChanged: (v) => set((cfg) => cfg.copyWith(exifMode: v)),
          ),
          // EXIF fields, only in automatic mode.
          if (cfg.exifMode == ExifMode.auto)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 2),
              child: Wrap(
                spacing: 4,
                runSpacing: 2,
                children: ExifField.values.map((field) {
                  final selected =
                      cfg.enabledExifFields.isEmpty ||
                      cfg.enabledExifFields.contains(field);
                  return _ExifFieldChip(
                    label: field.displayLabelKey.tr(),
                    selected: selected,
                    onTap: () {
                      final s = Set<ExifField>.from(cfg.enabledExifFields);
                      if (cfg.enabledExifFields.isEmpty) {
                        s.addAll(ExifField.values);
                        s.remove(field);
                      } else if (selected) {
                        s.remove(field);
                        if (s.isEmpty) {
                          set((cfg) => cfg.copyWith(clearExifFields: true));
                          return;
                        }
                      } else {
                        s.add(field);
                        if (s.length == ExifField.values.length) {
                          set((cfg) => cfg.copyWith(clearExifFields: true));
                          return;
                        }
                      }
                      set((cfg) => cfg.copyWith(enabledExifFields: s));
                    },
                  );
                }).toList(),
              ),
            ),
          if (cfg.exifMode == ExifMode.custom)
            _ExifTextField(
              initialText: cfg.customExifText,
              onChanged: (v) {
                set(
                  (cfg) => cfg.copyWith(
                    customExifText: v.isEmpty ? null : v,
                    clearCustomExif: v.isEmpty,
                  ),
                );
              },
            ),
          _FontFamilyTile(
            label: tr('watermarkFontFamily'),
            value: cfg.fontFamily,
            onChanged: (v) =>
                set((cfg) => cfg.copyWith(fontFamily: v, clearFontFamily: v == null)),
          ),
          DevelopSliderTile(
            label: tr('watermarkFontSize'),
            value: cfg.fontSize,
            min: 8,
            max: 36,
            suffix: ' pt',
            onChanged: (v) => set((cfg) => cfg.copyWith(fontSize: v)),
          ),
          _FontWeightTile(
            label: tr('watermarkFontWeight'),
            value: cfg.fontWeightIndex,
            onChanged: (v) => set((cfg) => cfg.copyWith(fontWeightIndex: v)),
          ),
          DevelopSliderTile(
            label: tr('watermarkTextOpacity'),
            value: cfg.textOpacity * 100,
            min: 0,
            max: 100,
            suffix: '%',
            onChanged: (v) => set((cfg) => cfg.copyWith(textOpacity: v / 100)),
          ),
          DevelopSliderTile(
            label: tr('watermarkTextPadding'),
            value: cfg.textPadding,
            min: 4,
            max: 60,
            suffix: ' px',
            onChanged: (v) => set((cfg) => cfg.copyWith(textPadding: v)),
          ),
        ],
      ],
    );
  }

  Widget _buildResetButton(void Function() onReset) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: OutlinedButton.icon(
        onPressed: onReset,
        icon: const Icon(Icons.refresh, size: 16),
        label: Text(tr('reset')),
        style: OutlinedButton.styleFrom(
          foregroundColor: AppColors.text2,
        ),
      ),
    );
  }
}

// ---- Widgets of this section ----

/// Height of dropdowns and segmented buttons. With its margins a row is 48 high on touch screens
/// and 40 with a mouse. Grows with the text.
double _controlHeight(BuildContext context) => math.max(AppSpacing.hitPointer, AppSpacing.hitFor(Theme.of(context).platform) - 8);

/// Label on the left of a row, looking like that of a slider. Wraps into two lines when it does not
/// fit.
class _RowLabel extends StatelessWidget {
  final String text;
  const _RowLabel(this.text);

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(right: AppSpacing.sm),
    child: Text(
      text,
      style: AppTypography.label.copyWith(color: AppColors.text2),
      maxLines: 2,
      overflow: TextOverflow.ellipsis,
    ),
  );
}

/// Centered text in a segmented button.
class _SegText extends StatelessWidget {
  final String text;
  final TextStyle style;
  const _SegText(this.text, {required this.style});

  @override
  Widget build(BuildContext context) => Center(
    heightFactor: 1,
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 4),
      child: SegmentLabel(text, style: style),
    ),
  );
}

/// Row with a dropdown.
class _DropdownTile<T> extends StatelessWidget {
  final String label;
  final T? value;
  final List<DropdownMenuItem<T?>> items;
  final ValueChanged<T?>? onChanged;
  const _DropdownTile({
    required this.label,
    required this.value,
    required this.items,
    this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
      child: Row(
        children: [
          Expanded(flex: 4, child: _RowLabel(label)),
          Expanded(
            flex: 7,
            child: Container(
              constraints: BoxConstraints(minHeight: _controlHeight(context)),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(4),
                border: Border.all(color: AppColors.outline),
              ),
              padding: const EdgeInsets.symmetric(horizontal: 8),
              child: DropdownButtonHideUnderline(
                child: DropdownButton<T?>(
                  value: value,
                  isExpanded: true,
                  isDense: true,
                  dropdownColor: AppColors.surface,
                  // A dropdown does not inherit the font around it.
                  style: DefaultTextStyle.of(context).style.merge(AppTypography.label),
                  items: items,
                  onChanged: onChanged,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Text of a dropdown item.
class _DropLabel extends StatelessWidget {
  final String text;
  const _DropLabel(this.text);

  @override
  Widget build(BuildContext context) {
    return Text(text, style: AppTypography.label, maxLines: 1, overflow: TextOverflow.ellipsis);
  }
}

/// Row with a color picker.
class _ColorTile extends StatelessWidget {
  final String label;
  final Color color;
  final ValueChanged<Color> onChanged;
  const _ColorTile({
    required this.label,
    required this.color,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
      child: Row(
        children: [
          Expanded(flex: 4, child: _RowLabel(label)),
          Expanded(
            flex: 7,
            child: Row(
              children: [
                _buildColorPicker(context),
                const SizedBox(width: 10),
                Flexible(child: _buildHexLabel()),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildColorPicker(BuildContext context) {
    return GestureDetector(
      onTap: () async {
        final newColor = await showColorPickerDialog(
          context,
          color,
          title: const SizedBox.shrink(),
          width: 40,
          height: 40,
          borderRadius: 4,
          spacing: 5,
          runSpacing: 5,
          wheelDiameter: 165,
          showColorCode: true,
          colorCodeHasColor: true,
          showColorName: true,
          showMaterialName: true,
          enableOpacity: false,
          enableTonalPalette: false,
          pickersEnabled: const <ColorPickerType, bool>{
            ColorPickerType.both: false,
            ColorPickerType.primary: false,
            ColorPickerType.accent: false,
            ColorPickerType.bw: false,
            ColorPickerType.custom: false,
            ColorPickerType.wheel: true,
          },
          constraints: const BoxConstraints(minWidth: 300, maxWidth: 320),
        );
        onChanged(newColor);
      },
      child: Container(
        width: 28,
        height: 28,
        decoration: BoxDecoration(
          color: color,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: AppColors.hairline),
        ),
      ),
    );
  }

  Widget _buildHexLabel() {
    return Text(
      // Opacity cannot be chosen: show RGB only.
      '#${(color.toARGB32() & 0xFFFFFF).toRadixString(16).padLeft(6, '0').toUpperCase()}',
      style: AppTypography.caption.copyWith(
        fontFeatures: const [FontFeature.tabularFigures()],
        color: AppColors.text3,
      ),
    );
  }
}

/// Row with a segmented choice, such as light and dark.
class _SegmentedTile<T> extends StatelessWidget {
  final String label;
  final T value;
  final List<_SegItem<T>> items;
  final ValueChanged<T> onChanged;
  const _SegmentedTile({
    required this.label,
    required this.value,
    required this.items,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
      child: Row(
        children: [
          Expanded(flex: 4, child: _RowLabel(label)),
          Expanded(
            flex: 7,
            child: Row(
              children: items
                  .map(
                    (item) => _SegButton(
                      item: item,
                      selected: value == item.value,
                      onTap: () => onChanged(item.value),
                    ),
                  )
                  .toList(),
            ),
          ),
        ],
      ),
    );
  }
}

class _SegItem<T> {
  final T value;
  final String label;
  const _SegItem({required this.value, required this.label});
}

class _SegButton<T> extends StatelessWidget {
  final _SegItem<T> item;
  final bool selected;
  final VoidCallback onTap;
  const _SegButton({
    required this.item,
    required this.selected,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final primary = Theme.of(context).colorScheme.primary;
    return Expanded(
      child: Material(
        color: selected ? primary.withValues(alpha: 0.2) : AppColors.inset,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(AppRadii.small),
          side: BorderSide(color: selected ? primary : AppColors.hairline),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: ConstrainedBox(
            constraints: BoxConstraints(minHeight: _controlHeight(context)),
            child: _SegText(
              item.label,
              style: AppTypography.label.copyWith(color: selected ? primary : AppColors.text2),
            ),
          ),
        ),
      ),
    );
  }
}

/// Row to choose the font.
class _FontFamilyTile extends StatelessWidget {
  final String label;
  final String? value;
  final ValueChanged<String?> onChanged;
  const _FontFamilyTile({
    required this.label,
    required this.value,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
      child: Row(
        children: [
          Expanded(flex: 4, child: _RowLabel(label)),
          Expanded(flex: 7, child: _buildFontDropdown(context)),
        ],
      ),
    );
  }

  Widget _buildFontDropdown(BuildContext context) {
    const fonts = [
      null,
      'Roboto',
      'Open Sans',
      'Lato',
      'Montserrat',
      'Raleway',
      'Poppins',
      'Source Sans Pro',
      'Noto Sans',
      'Inter',
      'Courier New',
      'monospace',
    ];
    return Container(
      constraints: BoxConstraints(minHeight: _controlHeight(context)),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(4),
        border: Border.all(color: AppColors.outline),
      ),
      padding: const EdgeInsets.symmetric(horizontal: 8),
      child: DropdownButtonHideUnderline(
        child: DropdownButton<String?>(
          value: value,
          isExpanded: true,
          isDense: true,
          dropdownColor: AppColors.surface,
          // A dropdown does not inherit the font around it.
          style: DefaultTextStyle.of(context).style.merge(AppTypography.label),
          items: fonts.map((f) {
            return DropdownMenuItem<String?>(
              value: f,
              child: Text(
                f ?? tr('watermarkFontSystem'),
                style: AppTypography.label.copyWith(fontFamily: f),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            );
          }).toList(),
          onChanged: onChanged,
        ),
      ),
    );
  }
}

/// Text field for custom EXIF text.
class _ExifTextField extends StatefulWidget {
  final String? initialText;
  final ValueChanged<String> onChanged;

  const _ExifTextField({required this.initialText, required this.onChanged});

  @override
  State<_ExifTextField> createState() => _ExifTextFieldState();
}

class _ExifTextFieldState extends State<_ExifTextField> {
  late final TextEditingController _controller;
  bool _isInternalUpdate = false;

  @override
  void initState() {
    super.initState();
    final text = widget.initialText ?? '';
    _controller = TextEditingController(text: text);
    if (text.isNotEmpty) {
      _controller.selection = TextSelection.fromPosition(
        TextPosition(offset: text.length),
      );
    }
    _controller.addListener(_onControllerChanged);
  }

  @override
  void didUpdateWidget(_ExifTextField old) {
    super.didUpdateWidget(old);
    if (widget.initialText != old.initialText &&
        widget.initialText != _controller.text) {
      _isInternalUpdate = true;
      final text = widget.initialText ?? '';
      _controller.text = text;
      if (text.isNotEmpty) {
        _controller.selection = TextSelection.fromPosition(
          TextPosition(offset: text.length),
        );
      }
      _isInternalUpdate = false;
    }
  }

  void _onControllerChanged() {
    if (!_isInternalUpdate) {
      widget.onChanged(_controller.text);
    }
  }

  @override
  void dispose() {
    _controller.removeListener(_onControllerChanged);
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
      child: TextField(
        controller: _controller,
        style: AppTypography.label.copyWith(color: AppColors.text),
        decoration: InputDecoration(
          isDense: true,
          hintText: tr('watermarkExifCustomHint'),
          hintStyle: AppTypography.label.copyWith(
            color: AppColors.text3,
          ),
          enabledBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(4),
            borderSide: const BorderSide(color: AppColors.outline),
          ),
          focusedBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(4),
            borderSide: BorderSide(
              color: Theme.of(context).colorScheme.primary,
            ),
          ),
          contentPadding: const EdgeInsets.symmetric(
            horizontal: 10,
            vertical: 8,
          ),
        ),
      ),
    );
  }
}

/// Row to choose the font weight.
class _FontWeightTile extends StatelessWidget {
  final String label;
  final int value; // 0=w400 .. 4=w800
  final ValueChanged<int> onChanged;
  const _FontWeightTile({
    required this.label,
    required this.value,
    required this.onChanged,
  });

  static List<(FontWeight, String)> _weights(BuildContext context) => [
    (FontWeight.w400, tr('watermarkWeightLight')),
    (FontWeight.w500, tr('watermarkWeightRegular')),
    (FontWeight.w600, tr('watermarkWeightMedium')),
    (FontWeight.w700, tr('watermarkWeightBold')),
    (FontWeight.w800, tr('watermarkWeightHeavy')),
  ];

  @override
  Widget build(BuildContext context) {
    final weights = _weights(context);
    final idx = value.clamp(0, weights.length - 1);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
      // Five weights: label above, buttons over the full width.
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 4,
        children: [
          _RowLabel(label),
          Row(
            children: List.generate(weights.length, (i) {
              final selected = i == idx;
              final (fw, name) = weights[i];
              return _WeightButton(
                name: name,
                fontWeight: fw,
                selected: selected,
                onTap: () => onChanged(i),
              );
            }),
          ),
        ],
      ),
    );
  }
}

class _WeightButton extends StatelessWidget {
  final String name;
  final FontWeight fontWeight;
  final bool selected;
  final VoidCallback onTap;
  const _WeightButton({
    required this.name,
    required this.fontWeight,
    required this.selected,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final primary = Theme.of(context).colorScheme.primary;
    return Expanded(
      child: Material(
        color: selected ? primary.withValues(alpha: 0.2) : AppColors.inset,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(AppRadii.small),
          side: BorderSide(color: selected ? primary : AppColors.hairline),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: ConstrainedBox(
            constraints: BoxConstraints(minHeight: _controlHeight(context)),
            child: _SegText(
              name,
              style: AppTypography.caption.copyWith(fontWeight: fontWeight, color: selected ? primary : AppColors.text2),
            ),
          ),
        ),
      ),
    );
  }
}

/// Row to choose a file and clear it.
class _ImportTile extends StatelessWidget {
  final String label;
  final String? currentFile;
  final Future<void> Function() onImport;
  final VoidCallback onClear;
  const _ImportTile({
    required this.label,
    required this.currentFile,
    required this.onImport,
    required this.onClear,
  });

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
      child: Row(
        children: [
          Expanded(flex: 4, child: _RowLabel(label)),
          Expanded(
            flex: 7,
            child: currentFile != null
                ? _buildFileInfo()
                : _buildImportButton(),
          ),
        ],
      ),
    );
  }

  Widget _buildFileInfo() {
    return Row(
      children: [
        const Icon(
          Icons.image,
          size: 14,
          color: AppColors.text2,
        ),
        const SizedBox(width: 6),
        Expanded(
          child: Text(
            currentFile!,
            style: AppTypography.caption.copyWith(
              fontFeatures: const [FontFeature.tabularFigures()],
              color: AppColors.text2,
            ),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ),
        const SizedBox(width: 4),
        InkWell(
          onTap: onClear,
          customBorder: const CircleBorder(),
          child: const Padding(
            padding: EdgeInsets.all(9),
            child: Icon(Icons.close, size: 14, color: AppColors.text2),
          ),
        ),
      ],
    );
  }

  Widget _buildImportButton() {
    return OutlinedButton.icon(
      onPressed: onImport,
      icon: const Icon(Icons.file_upload_outlined, size: 14),
      label: Text(tr('import'), style: AppTypography.label),
      style: OutlinedButton.styleFrom(
        visualDensity: VisualDensity.compact,
        foregroundColor: AppColors.text2,
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      ),
    );
  }
}

// Chip to select an EXIF field.

class _ExifFieldChip extends StatelessWidget {
  final String label;
  final bool selected;
  final VoidCallback onTap;
  const _ExifFieldChip({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final primary = Theme.of(context).colorScheme.primary;
    return Material(
      color: selected ? primary.withValues(alpha: 0.25) : AppColors.inset,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppRadii.small),
        side: BorderSide(color: selected ? primary.withValues(alpha: 0.5) : AppColors.hairline),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
          child: Text(
            label,
            style: AppTypography.caption.copyWith(color: selected ? primary : AppColors.text2),
          ),
        ),
      ),
    );
  }
}
