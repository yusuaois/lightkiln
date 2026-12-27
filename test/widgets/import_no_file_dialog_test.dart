// Picking photos on a Linux desktop that has no service for file dialogs.
import 'dart:io';

import 'package:lightkiln/widgets/app/import_photos.dart';
// ignore: implementation_imports
import 'package:file_picker/src/platform/file_picker_platform_interface.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/translations.dart';

/// Every dialog of the base class fails.
class _NoDialog extends FilePickerPlatform {}

void main() {
  testWidgets('a message names what is missing', (tester) async {
    loadTranslations('en-US');
    final before = FilePickerPlatform.instance;
    FilePickerPlatform.instance = _NoDialog();
    addTearDown(() => FilePickerPlatform.instance = before);
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(onPressed: () => importPhotos(context), child: const Text('pick')),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('pick'));
    await tester.pumpAndSettle();
    expect(find.textContaining('xdg-desktop-portal'), findsOneWidget);
  }, skip: !Platform.isLinux);
}
