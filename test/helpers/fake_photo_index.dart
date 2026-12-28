import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

typedef IndexedPhoto = ({String path, int time, int width, int height});

/// Stands in for the index that Android keeps of all photos. Answers as `PhotoLibrary.kt` does.
class FakePhotoIndex {
  FakePhotoIndex(this.photos) {
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_channel, _answer);
    addTearDown(() => messenger.setMockMethodCallHandler(_channel, null));
  }

  static const _channel = MethodChannel('lightkiln/photos');

  /// The newest first.
  List<IndexedPhoto> Function() photos;

  /// The thumbnail of every photo. Null when there is none.
  Uint8List? thumbnail;

  /// Why the photos cannot be listed.
  String? error;

  final calls = <MethodCall>[];

  Future<Object?> _answer(MethodCall call) async {
    calls.add(call);
    if (call.method == 'thumbnail') return thumbnail ?? (throw PlatformException(code: 'photos', message: 'none'));
    if (error != null) throw PlatformException(code: 'photos', message: error);
    final photos = this.photos();
    return {
      'paths': [for (final photo in photos) photo.path].join('\u0000'),
      'ids': Int64List.fromList([for (var i = 0; i < photos.length; i++) 100 + i]),
      'times': Int64List.fromList([for (final photo in photos) photo.time]),
      'widths': Int32List.fromList([for (final photo in photos) photo.width]),
      'heights': Int32List.fromList([for (final photo in photos) photo.height]),
    };
  }
}
