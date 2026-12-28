import 'dart:isolate';
import 'dart:ui' as ui;

import 'package:easy_localization/easy_localization.dart';
import 'package:path/path.dart' as p;

import '../../services/image/image_loader.dart';
import '../../services/image/media_store.dart';
import '../../services/permission/storage_permission_service.dart';
import '../tether/tether_state.dart';
import 'photo_library.dart';

/// The photos in the index of Android. An album is a folder that has photos.
class AndroidPhotoLibrary extends PhotoLibrary {
  AndroidPhotoLibrary(super.mode);

  /// All photos as read last, by path.
  Map<String, LibraryPhoto> _photos = const {};

  @override
  Future<bool> access({bool ask = false}) =>
      ask ? StoragePermissionService.requestAllFilesAccess() : StoragePermissionService.isAllFilesAccessGranted();

  @override
  Future<List<PhotoAlbum>> albums() async {
    final columns = await MediaStore.list();
    final mode = this.mode;
    final names = {
      '': tr('photosRecent'),
      '/DCIM/Camera': tr('albumCamera'),
      '/DCIM/Screenshots': tr('albumScreenshots'),
      '/Pictures/Screenshots': tr('albumScreenshots'),
      '/Download': tr('albumDownloads'),
    };
    final (albums, photos) = await Isolate.run(() => _group(columns, mode, names));
    _photos = photos;
    return albums;
  }

  /// [names] are those of the folders with these endings. The empty one is for all photos.
  static (List<PhotoAlbum>, Map<String, LibraryPhoto>) _group(
    MediaColumns columns,
    ImportMode mode,
    Map<String, String> names,
  ) {
    final paths = columns.paths;
    final ids = columns.ids, times = columns.times, widths = columns.widths, heights = columns.heights;
    final kept = filterByImportMode(paths, mode).toSet();
    final photos = <String, LibraryPhoto>{};
    final skipped = <ImportSkip, int>{};
    final folders = <String, (List<LibraryPhoto>, Map<ImportSkip, int>)>{};
    for (final (i, path) in paths.indexed) {
      final (inFolder, leftOut) = folders[p.dirname(path)] ??= ([], {});
      if (kept.contains(path)) {
        final sized = widths[i] > 0 && heights[i] > 0;
        final ratio = sized ? widths[i] / heights[i] : null;
        inFolder.add(photos[path] = LibraryPhoto(path, path: path, time: times[i], ratio: ratio, mediaId: ids[i]));
      } else if (!path.toLowerCase().endsWith('.gif')) {
        final why = importSkip(path, mode);
        skipped[why] = (skipped[why] ?? 0) + 1;
        leftOut[why] = (leftOut[why] ?? 0) + 1;
      }
    }
    final endings = names.entries.where((entry) => entry.key.isNotEmpty);
    String nameOf(String folder) {
      for (final MapEntry(key: ending, value: name) in endings) {
        if (folder.endsWith(ending)) return name;
      }
      return p.basename(folder);
    }

    return (
      [
        PhotoAlbum('', names['']!, [...photos.values], skipped: skipped),
        for (final MapEntry(key: folder, value: (photos, skipped)) in folders.entries)
          if (photos.isNotEmpty) PhotoAlbum(folder, nameOf(folder), photos, skipped: skipped),
      ],
      photos,
    );
  }

  @override
  LibraryPhoto fileAt(String path) => _photos[path] ?? super.fileAt(path);

  @override
  Future<ui.Image?> quickThumbnail(LibraryPhoto photo, int width) async {
    final id = photo.mediaId;
    final jpeg = id == null ? null : await MediaStore.thumbnail(id, width);
    return jpeg == null ? null : ImageLoader.decodeBytes(jpeg, targetWidth: width);
  }
}
