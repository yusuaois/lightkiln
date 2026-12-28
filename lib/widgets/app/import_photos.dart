import 'dart:io';

import 'package:easy_localization/easy_localization.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../screens/photo_picker_screen.dart';
import '../../state/providers.dart';

/// Lets the user pick photos and imports them. Reports how many were not imported and why.
Future<void> importPhotos(BuildContext context) async {
  // The widget with the button may be gone after picking (a tethered photo arrived, the phone was
  // rotated), and [context] is invalid then.
  final container = ProviderScope.containerOf(context, listen: false);
  final messenger = ScaffoldMessenger.of(context);
  final navigator = Navigator.of(context);
  final List<String> paths;
  if (Platform.isAndroid || Platform.isIOS) {
    // The file picker would copy the photos.
    paths = await pickPhotos(navigator) ?? const [];
  } else {
    final FilePickerResult? picked;
    try {
      picked = await FilePicker.pickFiles(dialogTitle: tr('imageChoose'), lockParentWindow: true);
    } catch (e) {
      // On Linux the dialog comes from a service that a small desktop may not have.
      if (!Platform.isLinux) rethrow;
      debugPrint('[Import] No file dialog: $e');
      messenger.showSnackBar(SnackBar(content: Text(tr('fileDialogMissing'))));
      return;
    }
    paths = [for (final file in picked?.files ?? const <PlatformFile>[]) ?file.path];
  }
  if (paths.isEmpty) return;
  final skips = importSkips(
    paths,
    container.read(importModeProvider),
    listed: {for (final shot in container.read(shotsNotifierProvider)) shot.path},
  );
  container.read(shotsNotifierProvider.notifier).addFiles(paths);
  if (skips.isEmpty) return;
  messenger.showSnackBar(
    SnackBar(
      content: Text(
        [
          for (final why in ImportSkip.values)
            if (skips[why] case final n?)
              switch (why) {
                ImportSkip.rawTwin => tr('importSkippedTwins', args: ['$n']),
                ImportSkip.notRaw => tr('importSkippedNotRaw', args: ['$n']),
                ImportSkip.unsupported => tr('importSkippedUnsupported', args: ['$n']),
              },
        ].join('\n'),
      ),
    ),
  );
}
