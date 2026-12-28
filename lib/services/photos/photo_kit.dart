import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../debug/error_log.dart';

/// Which photos the user lets the app see.
enum PhotoAccess { none, some, all }

/// The photo library of iOS (`PhotoLibrary.swift`).
abstract final class PhotoKit {
  static const _channel = MethodChannel('lightkiln/photo_library');

  /// The first time, the system asks the user.
  static Future<PhotoAccess> access() async =>
      PhotoAccess.values.byName((await _channel.invokeMethod<String>('access'))!);

  /// Lets the user change which photos the app sees. For [PhotoAccess.some].
  static Future<void> select() => _channel.invokeMethod('select');

  /// All photos, newest first, and the albums.
  static Future<PhotoColumns> list() async => PhotoColumns((await _channel.invokeMapMethod<String, Object?>('list'))!);

  /// A JPEG of a photo. With [quick] only what is on the device, which can be small and blurred. Null without one, also
  /// when iOS doesn't answer.
  static Future<Uint8List?> thumbnail(String id, int width, {required bool quick}) => _channel
      .invokeMethod<Uint8List>('thumbnail', {'id': id, 'width': width, 'quick': quick})
      .timeout(const Duration(seconds: 20), onTimeout: () => null);

  /// Free space in bytes, null when unknown.
  static Future<int?> freeSpace() => _channel.invokeMethod<int>('space');

  /// The ids of the photos that have a copy in [folder].
  static Future<Set<String>> copied(String folder) async => {
    ...?await _channel.invokeListMethod<String>('copied', {'folder': folder}),
  };

  /// Seconds without any data after which [copy] gives up. iOS sometimes never says that a download has ended.
  static const _patience = 60;

  /// Copies a photo into [folder], unless its copy is there. Null when this fails, for example without a network for a
  /// photo in iCloud.
  ///
  /// [onProgress] gets the part that is downloaded.
  static Future<({String path, bool isNew})?> copy(String id, String folder, {ValueChanged<double>? onProgress}) async {
    var quiet = 0;
    _channel.setMethodCallHandler((call) async {
      quiet = 0;
      if (call.arguments case final num part) onProgress?.call(part.toDouble());
    });
    // Counts the seconds one by one, because the app can be suspended in between.
    final watch = Timer.periodic(const Duration(seconds: 1), (_) {
      if (++quiet == _patience) unawaited(cancel());
    });
    try {
      final [path, isNew] = (await _channel.invokeListMethod<Object>('copy', {'id': id, 'folder': folder}))!;
      return (path: path as String, isNew: isNew as bool);
    } on PlatformException catch (e, stack) {
      final reason = quiet < _patience ? describeError(e, stack) : 'nothing arrived for $_patience s';
      debugPrint('[Import] cannot copy a photo from the library: $reason');
      return null;
    } finally {
      watch.cancel();
    }
  }

  /// Ends [copy], which fails then.
  static Future<void> cancel() => _channel.invokeMethod('cancel');
}

/// The library in columns. Take a long one apart in an isolate.
extension type PhotoColumns(Map<String, Object?> _columns) {
  List<String> get ids => _strings('ids');

  /// File names, empty when unknown.
  List<String> get names => _strings('names');

  /// When the photo was taken, in milliseconds since 1970.
  Int64List get times => _columns['times']! as Int64List;

  /// Size of the upright photo.
  Int32List get widths => _columns['widths']! as Int32List;
  Int32List get heights => _columns['heights']! as Int32List;

  /// 1 for a photo that has a RAW file, also next to a JPG.
  Uint8List get raw => _columns['raw']! as Uint8List;

  /// The photos are positions in the other columns.
  Iterable<({String id, String name, Int32List photos})> get albums => [
    for (final album in (_columns['albums']! as List).cast<Map<Object?, Object?>>())
      (id: album['id']! as String, name: album['name']! as String, photos: album['photos']! as Int32List),
  ];

  List<String> _strings(String column) => switch (_columns[column]! as String) {
    '' => const [],
    final all => all.split('\u001F'),
  };
}

/// There is not enough space for copies of the chosen photos. In bytes.
class PhotosDiskFullException implements Exception {
  const PhotosDiskFullException(this.needed, this.free);

  final int needed, free;

  @override
  String toString() => 'PhotosDiskFullException: needs $needed bytes, $free free';
}
