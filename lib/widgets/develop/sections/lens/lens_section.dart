import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/models/lens_correction_params.dart';
import '../../../../core/models/perspective_params.dart';
import '../../../../core/theme/app_colors.dart';
import '../../../../core/theme/app_typography.dart';
import '../../../../services/lens/lensfun_database.dart';
import '../../../../state/providers.dart';
import '../shared.dart';

class LensSection extends ConsumerStatefulWidget {
  const LensSection({super.key});

  @override
  ConsumerState<LensSection> createState() => _LensSectionState();
}

class _LensSectionState extends ConsumerState<LensSection> {
  bool _detecting = false;

  @override
  void initState() {
    super.initState();
    // Loading the database takes a moment: start when this page opens, so that it is ready for
    // "Auto". An error is reported when that is pressed.
    LensfunDatabase.instance.load().ignore();
  }

  void _setLens(LensCorrectionParams Function(LensCorrectionParams lens) edit) {
    ref.read(documentProvider.notifier).edit(
      (d) => d.copyWith(geometry: d.geometry.copyWith(lens: edit(d.geometry.lens))),
    );
  }

  /// Applies the detected correction as one discrete edit.
  void _applyLens(LensCorrectionParams v) {
    ref.read(documentProvider.notifier).apply(
      (d) => d.copyWith(geometry: d.geometry.copyWith(lens: v)),
      labelKeys: const ['lens'],
    );
  }

  void _setPersp(PerspectiveParams Function(PerspectiveParams persp) edit) {
    ref.read(documentProvider.notifier).edit(
      (d) => d.copyWith(geometry: d.geometry.copyWith(perspective: edit(d.geometry.perspective))),
    );
  }

  Future<void> _autoDetect() async {
    final image = ref.read(imageNotifierProvider).value;
    final metadata = image?.metadata;
    final source = ref.read(documentProvider).doc?.source;
    if (image == null || metadata == null || source == null) {
      _snack(context, tr('lensNoMetadata'));
      return;
    }
    setState(() => _detecting = true);
    try {
      final LensAutoCorrection? found;
      try {
        found = await LensfunDatabase.instance.auto(
          cameraMake: metadata.cameraMake,
          cameraModel: metadata.cameraModel,
          // Some cameras store the lens name in the field for the maker.
          lensNames: [metadata.lensModel, metadata.lensMake],
          focalLength: metadata.focalLength,
          aperture: metadata.aperture,
          width: source.width,
          height: source.height,
        );
      } catch (e) {
        debugPrint('[LensfunDB] Load failed: $e');
        if (mounted) _snack(context, tr('loadFailed', args: [tr('lensfunDatabase')]));
        return;
      }
      // When switching photos the document changes first and the image follows, so [metadata] may
      // belong to another document.
      if (!mounted || ref.read(documentProvider).path != image.path) return;
      if (found == null) {
        final lens = metadata.lensModel.trim();
        _snack(
          context,
          tr('lensNoProfile', namedArgs: {'camera': metadata.cameraModel, 'lens': lens.isEmpty ? '—' : lens}),
        );
        return;
      }
      // Replace everything: what the database lacks is off, and manual values do not stay.
      _applyLens(found.params);
      _snack(context, tr('lensApplied', namedArgs: {'lens': found.lens}));
    } finally {
      if (mounted) setState(() => _detecting = false);
    }
  }

  // ── CA + Distortion + Vignetting ──
  List<Widget> _buildLensControls(LensCorrectionParams lens) {
    return [
      // Lateral chromatic aberration.
      SwitchTile.header(
        label: tr('lensCAEnabled'),
        value: lens.enabled,
        onChanged: (v) => _setLens((lens) => lens.copyWith(enabled: v)),
      ),
      _AnimatedSection(
        expanded: lens.enabled,
        children: [
          DevelopSliderTile(
            label: tr('lensCARed'),
            value: lens.caRed,
            min: 0.8,
            max: 1.2,
            fractionDigits: 4,
            resetValue: 1.0,
            onChanged: (v) => _setLens((lens) => lens.copyWith(caRed: v)),
          ),
          DevelopSliderTile(
            label: tr('lensCABlue'),
            value: lens.caBlue,
            min: 0.8,
            max: 1.2,
            fractionDigits: 4,
            resetValue: 1.0,
            onChanged: (v) => _setLens((lens) => lens.copyWith(caBlue: v)),
          ),
        ],
      ),

      // Distortion.
      SwitchTile.header(
        label: tr('lensDistortionEnabled'),
        value: lens.distortionEnabled,
        onChanged: (v) => _setLens((lens) => lens.copyWith(distortionEnabled: v)),
      ),
      _AnimatedSection(
        expanded: lens.distortionEnabled,
        children: [
          DevelopSliderTile(
            label: tr('lensDistortionScale'),
            value: lens.distortionScale,
            min: 0.7,
            max: 1.4,
            fractionDigits: 3,
            resetValue: 1.0,
            onChanged: (v) => _setLens((lens) => lens.copyWith(distortionScale: v)),
          ),
          DevelopSliderTile(
            label: tr('lensDistortionK1'),
            value: lens.distortionK1,
            min: -0.5,
            max: 0.5,
            fractionDigits: 4,
            resetValue: 0.0,
            onChanged: (v) => _setLens((lens) => lens.copyWith(distortionK1: v)),
          ),
          DevelopSliderTile(
            label: tr('lensDistortionK2'),
            value: lens.distortionK2,
            min: -0.5,
            max: 0.5,
            fractionDigits: 4,
            resetValue: 0.0,
            onChanged: (v) => _setLens((lens) => lens.copyWith(distortionK2: v)),
          ),
          DevelopSliderTile(
            label: tr('lensDistortionK3'),
            value: lens.distortionK3,
            min: -0.5,
            max: 0.5,
            fractionDigits: 4,
            resetValue: 0.0,
            onChanged: (v) => _setLens((lens) => lens.copyWith(distortionK3: v)),
          ),
          DevelopSliderTile(
            label: tr('lensDistortionK4'),
            value: lens.distortionK4,
            min: -0.5,
            max: 0.5,
            fractionDigits: 4,
            resetValue: 0.0,
            onChanged: (v) => _setLens((lens) => lens.copyWith(distortionK4: v)),
          ),
          DevelopSliderTile(
            label: tr('lensDistortionK5'),
            value: lens.distortionK5,
            min: -0.5,
            max: 0.5,
            fractionDigits: 4,
            resetValue: 0.0,
            onChanged: (v) => _setLens((lens) => lens.copyWith(distortionK5: v)),
          ),
        ],
      ),

      // Vignetting.
      SwitchTile.header(
        label: tr('lensVignettingEnabled'),
        value: lens.vignettingEnabled,
        onChanged: (v) => _setLens((lens) => lens.copyWith(vignettingEnabled: v)),
      ),
      _AnimatedSection(
        expanded: lens.vignettingEnabled,
        children: [
          DevelopSliderTile(
            label: tr('lensVignettingK1'),
            value: lens.vignettingK1,
            min: -1.0,
            max: 1.0,
            fractionDigits: 4,
            resetValue: 0.0,
            onChanged: (v) => _setLens((lens) => lens.copyWith(vignettingK1: v)),
          ),
          DevelopSliderTile(
            label: tr('lensVignettingK2'),
            value: lens.vignettingK2,
            min: -1.0,
            max: 1.0,
            fractionDigits: 4,
            resetValue: 0.0,
            onChanged: (v) => _setLens((lens) => lens.copyWith(vignettingK2: v)),
          ),
          DevelopSliderTile(
            label: tr('lensVignettingK3'),
            value: lens.vignettingK3,
            min: -1.0,
            max: 1.0,
            fractionDigits: 4,
            resetValue: 0.0,
            onChanged: (v) => _setLens((lens) => lens.copyWith(vignettingK3: v)),
          ),
        ],
      ),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final lens = ref.watch(
      documentProvider.select(
        (s) => s.doc?.geometry.lens ?? LensCorrectionParams.neutral,
      ),
    );
    final persp = ref.watch(
      documentProvider.select(
        (s) => s.doc?.geometry.perspective ?? PerspectiveParams.identity,
      ),
    );

    return SingleChildScrollView(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _buildLensHeader(lens, persp),
          ..._buildLensControls(lens),
          const SizedBox(height: 8),
          const Divider(height: 1, color: AppColors.hairline),
          _buildPerspectiveControls(persp),
        ],
      ),
    );
  }

  Widget _buildLensHeader(LensCorrectionParams lens, PerspectiveParams persp) {
    return SectionLabel(
      title: SectionTags.lens,
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          SectionTextAction(label: tr('auto'), busy: _detecting, onPressed: _autoDetect),
          if (!lens.isNeutral || !persp.isIdentity)
            SectionTextAction(
              label: tr('reset'),
              onPressed: () {
                ref.read(documentProvider.notifier).apply(
                  (d) => d.copyWith(
                    geometry: d.geometry.copyWith(
                      lens: LensCorrectionParams.neutral,
                      perspective: PerspectiveParams.identity,
                    ),
                  ),
                );
              },
            ),
        ],
      ),
    );
  }

  Widget _buildPerspectiveControls(PerspectiveParams persp) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SectionLabel(title: SectionTags.perspective),
        // Corners that the sliders cannot express (such as scaling per axis in older versions) are
        // rendered as they are, with the sliders at 0.
        if (persp.isCustom)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
            child: Text(
              tr('perspectiveCustom'),
              style: AppTypography.caption.copyWith(
                color: AppColors.text3,
              ),
            ),
          ),
        DevelopSliderTile(
          label: tr('perspectiveHorizontal'),
          value: persp.currentHorizontal(),
          min: -60,
          max: 60,
          fractionDigits: 1,
          resetValue: 0,
          onChanged: (v) => _setPersp((persp) => persp.withHorizontalKeystone(v)),
        ),
        DevelopSliderTile(
          label: tr('perspectiveVertical'),
          value: persp.currentVertical(),
          min: -60,
          max: 60,
          fractionDigits: 1,
          resetValue: 0,
          onChanged: (v) => _setPersp((persp) => persp.withVerticalKeystone(v)),
        ),
        const SizedBox(height: 12),
      ],
    );
  }
}

void _snack(BuildContext context, String msg) {
  ScaffoldMessenger.of(context).showSnackBar(
    SnackBar(
      content: Text(msg, style: AppTypography.label),
      duration: const Duration(seconds: 2),
      behavior: SnackBarBehavior.floating,
    ),
  );
}

class _AnimatedSection extends StatelessWidget {
  final bool expanded;
  final List<Widget> children;

  const _AnimatedSection({required this.expanded, required this.children});

  @override
  Widget build(BuildContext context) {
    return AnimatedSize(
      duration: const Duration(milliseconds: 220),
      curve: Curves.easeInOut,
      alignment: Alignment.topCenter,
      child: ClipRect(
        child: Align(
          alignment: Alignment.topCenter,
          heightFactor: expanded ? 1.0 : 0.0,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [const SizedBox(height: 4), ...children],
          ),
        ),
      ),
    );
  }
}
