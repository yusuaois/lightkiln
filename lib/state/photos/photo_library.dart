import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;

import '../../core/constants/raw_formats.dart';
import '../../core/models/tethered_shot.dart';
import '../../services/files/folder_access.dart';
import '../../services/image/source_probe.dart';
import '../tether/tether_state.dart';
import 'android_photo_library.dart';
import 'ios_photo_library.dart';

/// A photo that can be picked.
class LibraryPhoto {
  const LibraryPhoto(this.id, {this.path, this.time = 0, this.ratio, this.mediaId});

  /// The photo has the same id in every album and when it is read again.
  final String id;

  /// Null when the system does not tell it.
  final String? path;

  /// When it was taken, or else when the file was changed, in milliseconds since 1970.
  final int time;

  /// Width divided by height, null when unknown.
  final double? ratio;

  /// Its id in the index of Android, null when it is not in there.
  final int? mediaId;

  String? get name => path == null ? null : p.basename(path!);

  /// The format to show on it, null for RAW.
  String? get format => name == null || RawFormats.isRaw(name!) ? null : RawFormats.nameOf(name!);
}

/// Photos that are shown together: an album or a folder.
class PhotoAlbum {
  const PhotoAlbum(this.id, this.name, this.photos, {this.skipped = const {}});

  final String id;
  final String name;

  /// Newest first. In a folder by name.
  final List<LibraryPhoto> photos;

  /// How many are left out of [photos], and why.
  final Map<ImportSkip, int> skipped;
}

/// The photos that the user can pick, without those that the import mode leaves out.
///
/// Folders and files are the same everywhere, the albums come from the system.
abstract class PhotoLibrary {
  PhotoLibrary(this.mode);

  final ImportMode mode;

  /// Whether the app may read the photos. With [ask], the user is asked if not.
  Future<bool> access({bool ask = false});

  /// Whether folders can only be read with [access].
  bool get foldersNeedAccess => true;

  /// Whether the user lets the app see only some photos, as found by [access].
  bool get isLimited => false;

  /// Lets the user change which photos the app sees, when [isLimited].
  Future<void> changeLimited() async {}

  /// All photos, then the albums, those with the newest photos first.
  Future<List<PhotoAlbum>> albums();

  /// The photos in the folder [path]. Throws when it cannot be read.
  Future<PhotoAlbum> folder(String path) async {
    final mode = this.mode;
    final (:photos, :skipped) = await Isolate.run(() => _list(path, mode));
    return PhotoAlbum(path, p.basename(shownPath(path)), [for (final path in photos) fileAt(path)], skipped: skipped);
  }

  static ({List<String> photos, Map<ImportSkip, int> skipped}) _list(String folder, ImportMode mode) {
    final files = [
      for (final file in Directory(folder).listSync(followLinks: false))
        if (file is File && RawFormats.isSupported(file.path)) file.path,
    ];
    final names = {for (final path in files) path: p.basename(path).toLowerCase()};
    return (
      photos: filterByImportMode(files, mode)..sort((a, b) => names[a]!.compareTo(names[b]!)),
      skipped: importSkips(files, mode),
    );
  }

  /// The photo in the file [path].
  @protected
  LibraryPhoto fileAt(String path) => LibraryPhoto(path, path: path);

  /// A picture that the system has ready, null when there is none. It may be much smaller than [width].
  Future<ui.Image?> quickThumbnail(LibraryPhoto photo, int width) async => null;

  /// A picture made from the photo, null when it cannot be read.
  Future<ui.Image?> thumbnail(LibraryPhoto photo, int width) async =>
      (await TetheredShot.loadThumbnail(photo.path!, width: width)).thumbnail;

  /// Reads the ratio of a photo without one, null when it cannot be read.
  Future<double?> ratio(LibraryPhoto photo) async {
    final path = photo.path!;
    if (RawFormats.isRaw(path)) {
      final info = await SourceProbe.of(path);
      return info == null ? null : info.width / info.height;
    }
    // The size stands near the start of the file, after a preview and a color profile if there are any.
    for (final length in const [1 << 17, 1 << 21]) {
      try {
        final head = BytesBuilder(copy: false);
        await File(path).openRead(0, length).forEach(head.add);
        final buffer = await ui.ImmutableBuffer.fromUint8List(head.takeBytes());
        final image = await ui.ImageDescriptor.encoded(buffer);
        final ratio = image.width / image.height;
        image.dispose();
        buffer.dispose();
        return ratio;
      } catch (_) {
        // Not in there, or not a photo.
      }
    }
    return null;
  }

  /// The files to import, one for each of [photos]. Null for a photo that cannot be fetched.
  ///
  /// [onProgress] gets the part that is done.
  Stream<String?> files(List<LibraryPhoto> photos, {ValueChanged<double>? onProgress}) =>
      Stream.fromIterable([for (final photo in photos) photo.path]);
}

final photoLibraryProvider = Provider<PhotoLibrary>((ref) {
  final mode = ref.watch(importModeProvider);
  return defaultTargetPlatform == TargetPlatform.iOS ? IosPhotoLibrary(mode) : AndroidPhotoLibrary(mode);
});
