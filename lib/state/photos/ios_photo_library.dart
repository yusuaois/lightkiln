import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:ui' as ui;

import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:permission_handler/permission_handler.dart' show openAppSettings;

import '../../core/constants/raw_formats.dart';
import '../../services/app/keep_awake.dart';
import '../../services/image/image_loader.dart';
import '../../services/photos/photo_kit.dart';
import '../../utils/documents_folder.dart';
import '../tether/tether_state.dart';
import 'photo_library.dart';

/// The photo library of iOS. It doesn't tell where its photos are, so they are copied into `Photos` in the folder of
/// the app, where the edits are kept too.
///
/// A photo that has a RAW file is a RAW photo, also with a JPG next to it. The copy of a HEIC photo is a JPG.
class IosPhotoLibrary extends PhotoLibrary {
  IosPhotoLibrary(super.mode);

  var _access = PhotoAccess.none;

  @override
  Future<bool> access({bool ask = false}) async {
    // The system asks the first time, whatever [ask] is, and never again.
    _access = await PhotoKit.access();
    if (ask && _access == PhotoAccess.none) await openAppSettings();
    return _access != PhotoAccess.none;
  }

  @override
  bool get foldersNeedAccess => false;

  @override
  bool get isLimited => _access == PhotoAccess.some;

  @override
  Future<void> changeLimited() => PhotoKit.select();

  @override
  Future<List<PhotoAlbum>> albums() async {
    final columns = await PhotoKit.list();
    final mode = this.mode, recent = tr('photosRecent');
    return Isolate.run(() => _group(columns, mode, recent));
  }

  static List<PhotoAlbum> _group(PhotoColumns columns, ImportMode mode, String recent) {
    final ids = columns.ids, names = columns.names, times = columns.times, raw = columns.raw;
    final widths = columns.widths, heights = columns.heights;
    // Null for those that are left out.
    final photos = [
      for (final (i, id) in ids.indexed)
        if (raw[i] == 1 || mode != ImportMode.rawOnly && !names[i].toLowerCase().endsWith('.gif'))
          _LibraryPhoto(
            id,
            names[i],
            isRaw: raw[i] == 1,
            bytes: widths[i] * heights[i] * (raw[i] + 1),
            time: times[i],
            ratio: widths[i] > 0 && heights[i] > 0 ? widths[i] / heights[i] : 1.5,
          )
        else
          null,
    ];
    PhotoAlbum album(String id, String name, Iterable<int> positions) {
      final kept = [for (final i in positions) ?photos[i]];
      final skipped = mode == ImportMode.rawOnly ? positions.length - kept.length : 0;
      return PhotoAlbum(id, name, kept, skipped: {if (skipped > 0) ImportSkip.notRaw: skipped});
    }

    return [
      album('', recent, Iterable.generate(ids.length)),
      ...[
        for (final (:id, :name, :photos) in columns.albums)
          if (album(id, name, photos) case final album when album.photos.isNotEmpty) album,
      ]..sort((a, b) => b.photos.first.time.compareTo(a.photos.first.time)),
    ];
  }

  @override
  Future<ui.Image?> quickThumbnail(LibraryPhoto photo, int width) => _thumbnail(photo, width, quick: true);

  @override
  Future<ui.Image?> thumbnail(LibraryPhoto photo, int width) =>
      photo.path == null ? _thumbnail(photo, width, quick: false) : super.thumbnail(photo, width);

  Future<ui.Image?> _thumbnail(LibraryPhoto photo, int width, {required bool quick}) async {
    final jpeg = photo.path == null ? await PhotoKit.thumbnail(photo.id, width, quick: quick) : null;
    return jpeg == null ? null : ImageLoader.decodeBytes(jpeg, targetWidth: width);
  }

  /// The last import, until it has deleted the copies that a cancelled one leaves. The next one could get their paths
  /// before.
  static Future<void> _copying = Future.value();

  @override
  Stream<String?> files(List<LibraryPhoto> photos, {ValueChanged<double>? onProgress}) {
    final added = <String>[];
    var cancelled = false;
    late final StreamController<String?> files;

    Future<void> copy() async {
      try {
        final folder = p.join((await documentsFolder()).path, 'Photos');
        await _checkSpace(photos, folder);
        for (final (i, photo) in photos.indexed) {
          if (cancelled) break;
          onProgress?.call(i / photos.length);
          if (photo.path case final path?) {
            files.add(path);
            continue;
          }
          final copy = await PhotoKit.copy(
            photo.id,
            folder,
            onProgress: (part) => onProgress?.call((i + part) / photos.length),
          );
          if (copy != null && copy.isNew) added.add(copy.path);
          files.add(copy?.path);
        }
        if (cancelled) await Future.wait([for (final path in added) File(path).delete()]);
      } catch (e, stack) {
        files.addError(e, stack);
      }
      unawaited(files.close());
    }

    files = StreamController(
      onListen: () => _copying = _copying.then((_) => keepAwake(copy)),
      onCancel: () {
        if (files.isClosed) return null; // This also comes after the last file.
        cancelled = true;
        return PhotoKit.cancel();
      },
    );
    return files.stream;
  }

  /// Throws [PhotosDiskFullException] when the copies will not fit. iOS tells no file sizes, so this is an estimate.
  static Future<void> _checkSpace(List<LibraryPhoto> photos, String folder) async {
    final free = await PhotoKit.freeSpace();
    final copied = await PhotoKit.copied(folder);
    var needed = _reserve;
    for (final photo in photos) {
      if (photo is _LibraryPhoto && !copied.contains(photo.id)) needed += photo.bytes;
    }
    if (free != null && needed > _reserve && free < needed) throw PhotosDiskFullException(needed, free);
  }

  /// For the copy in progress and what the app writes meanwhile.
  static const _reserve = 200 << 20;
}

class _LibraryPhoto extends LibraryPhoto {
  const _LibraryPhoto(super.id, this.name, {required this.isRaw, required this.bytes, super.time, super.ratio});

  /// Empty when iOS doesn't tell it.
  @override
  final String name;
  final bool isRaw;

  /// About the size of the copy.
  final int bytes;

  @override
  String? get format => isRaw || name.isEmpty ? null : RawFormats.nameOf(name);
}
