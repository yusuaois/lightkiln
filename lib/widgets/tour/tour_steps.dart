import 'package:flutter/material.dart';

/// The steps of the tour in order, one line each. `docs/tour.md` tells how to change them.
///
/// A step whose icon is not on the screen is skipped, so buttons of one layout or platform can be listed too.
const tourSteps = [
  TourStep(Icons.folder_copy_outlined, 'folderImport', 'tourImport'), // Android
  TourStep(Icons.add_photo_alternate_outlined, 'imageChoose', 'tourImport'), // Other platforms
  TourStep(Icons.light_mode_outlined, 'tourTools', 'tourToolsText', wholeRow: true),
  TourStep(Icons.compare, 'tourCompare', 'tourCompareText'),
  TourStep(Icons.checklist_rounded, 'multiSelect', 'tourMultiSelect'),
  TourStep(Icons.ios_share_rounded, 'export', 'tourExport'),
  TourStep(Icons.more_vert, 'tourMore', 'tourMoreText'), // Portrait
  TourStep(Icons.photo_camera_outlined, 'tetherCamera', 'tourCamera'), // Landscape
];

class TourStep {
  const TourStep(this.icon, this.name, this.text, {this.wholeRow = false});

  /// Icon of the button, as written at the button.
  final IconData icon;

  /// Keys in `assets/translations`.
  final String name, text;

  /// Whether to circle the whole scrolling row of the button.
  final bool wholeRow;
}
