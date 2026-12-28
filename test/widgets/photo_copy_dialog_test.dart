// The dialog while photos are copied out of the photo library: how far it is, cancelling, errors.
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/services/app/user_error.dart';
import 'package:lightkiln/services/photos/photo_kit.dart';
import 'package:lightkiln/state/photos/photo_library.dart';
import 'package:lightkiln/state/tether/tether_state.dart';
import 'package:lightkiln/widgets/photos/photo_copy_dialog.dart';

import '../helpers/translations.dart';

/// The test decides what comes when.
class _Library extends PhotoLibrary {
  _Library() : super(ImportMode.all);

  late final StreamController<String?> copies = StreamController(onCancel: () => cancelled = true);
  late ValueChanged<double> onProgress;
  var cancelled = false;

  @override
  Future<bool> access({bool ask = false}) async => true;

  @override
  Future<List<PhotoAlbum>> albums() async => const [];

  @override
  Stream<String?> files(List<LibraryPhoto> photos, {ValueChanged<double>? onProgress}) {
    this.onProgress = onProgress!;
    return copies.stream;
  }
}

void main() {
  final nav = GlobalKey<NavigatorState>();
  late _Library library;

  setUp(() => loadTranslations('zh-CN'));

  Future<Future<List<String?>?>> start(WidgetTester tester) async {
    library = _Library();
    await tester.pumpWidget(MaterialApp(navigatorKey: nav, home: const Text('home')));
    final files = copyPhotos(nav.currentState!.overlay!.context, library, const [LibraryPhoto('a'), LibraryPhoto('b')]);
    await tester.pumpAndSettle();
    return files;
  }

  testWidgets('shows how far it is, and closes with the files, null for a photo that could not be fetched', (tester) async {
    final files = await start(tester);
    expect(find.text('正在复制照片 1/2…'), findsOneWidget);
    library.copies.add('/Photos/a.jpg');
    library.onProgress(0.75);
    await tester.pumpAndSettle();
    expect(find.text('正在复制照片 2/2…'), findsOneWidget);
    expect(tester.widget<LinearProgressIndicator>(find.byType(LinearProgressIndicator)).value, 0.75);

    library.copies.add(null);
    unawaited(library.copies.close());
    await tester.pumpAndSettle();
    expect(await files, ['/Photos/a.jpg', null]);
    expect(find.byType(AlertDialog), findsNothing);
  });

  testWidgets('cancel closes at once and stops the copying', (tester) async {
    final files = await start(tester);
    library.copies.add('/Photos/a.jpg');
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(await files, isNull);
    expect(library.cancelled, isTrue);
    expect(find.byType(AlertDialog), findsNothing);
  });

  testWidgets('without enough space it closes and says how much is needed', (tester) async {
    final files = await start(tester);
    final error = expectLater(files, throwsA(isA<PhotosDiskFullException>()));
    library.copies.addError(const PhotosDiskFullException(3 << 30, 200 << 20));
    await tester.pumpAndSettle();
    await error;
    expect(find.byType(AlertDialog), findsNothing);
    expect(userErrorText(const PhotosDiskFullException(3 << 30, 200 << 20)), '存储空间不足：约需 3.0 GB，剩余 200 MB');
  });
}
