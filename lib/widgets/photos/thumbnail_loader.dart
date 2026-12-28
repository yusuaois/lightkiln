import 'dart:async';
import 'dart:collection';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';

import '../../state/photos/photo_library.dart';

/// The picture of a photo. Notifies when it arrives, and again when a sharper one replaces it.
class Thumbnail extends ChangeNotifier {
  Thumbnail._(this._photo);

  final LibraryPhoto _photo;

  ui.Image? get image => _image;
  ui.Image? _image;

  /// Whether the photo cannot be read.
  bool get failed => _image == null && _tried > 0;

  int _users = 0;

  /// Whether it is in a queue or loading.
  bool _waiting = false;

  /// The width asked for, and the one that was last made from the photo.
  int _width = 0, _tried = 0;

  bool get _done => _tried >= _width || (_image?.width ?? 0) >= 0.75 * _width;

  int get _bytes => _image!.width * _image!.height * 4;

  void _show(ui.Image? image) {
    if (image != null) {
      _image?.dispose();
      _image = image;
    }
    notifyListeners();
  }
}

/// Loads the pictures of the photos on the screen, and keeps some of those that were there before.
///
/// The pictures that the system has ready come first. The ones that are too small are then replaced by one made from
/// the photo, which takes much longer.
class ThumbnailLoader {
  ThumbnailLoader(this._library, {this.hurried});

  final PhotoLibrary _library;

  /// Whether the photos pass too fast to make pictures of them. Call [resume] when that is over.
  final bool Function()? hurried;

  /// Shown or waited for, by photo.
  final _active = <String, Thumbnail>{};

  /// Not shown now. The one seen last is at the end.
  final _spare = <String, Thumbnail>{};
  int _spareBytes = 0;

  @visibleForTesting
  static int maxSpareBytes = 64 << 20;

  /// Longest first.
  final _quick = Queue<Thumbnail>(), _slow = Queue<Thumbnail>();
  int _quickRunning = 0, _slowRunning = 0;
  bool _disposed = false;

  /// How many pictures the system had ready, and how many were made from the photos.
  int _ready = 0, _made = 0;

  /// The picture of [photo], which arrives later if necessary, about [width] pixels wide. Give it back with [release].
  Thumbnail hold(LibraryPhoto photo, int width) {
    var thumbnail = _active[photo.id];
    if (thumbnail == null) {
      thumbnail = _spare.remove(photo.id);
      if (thumbnail != null) _spareBytes -= thumbnail._bytes;
      _active[photo.id] = thumbnail ??= Thumbnail._(photo);
    }
    thumbnail
      .._users += 1
      .._width = math.max(thumbnail._width, math.min(width, 1024));
    _load(thumbnail);
    return thumbnail;
  }

  void release(Thumbnail thumbnail) {
    thumbnail._users--;
    _putAway(thumbnail);
  }

  /// Starts what is waiting, as much as may run at once.
  void resume() {
    if (_disposed) return;
    while (_quickRunning < 6) {
      final thumbnail = _next(_quick);
      if (thumbnail == null) break;
      _quickRunning++;
      unawaited(_loadQuick(thumbnail));
    }
    while (_quick.isEmpty && _slowRunning < 3 && !(hurried?.call() ?? false)) {
      final thumbnail = _next(_slow);
      if (thumbnail == null) break;
      _slowRunning++;
      unawaited(_loadSlow(thumbnail));
    }
  }

  void dispose() {
    _disposed = true;
    debugPrint('[Import] pictures: $_ready from the system, $_made made from the photos');
    for (final thumbnail in _active.values.followedBy(_spare.values)) {
      thumbnail._image?.dispose();
    }
  }

  void _load(Thumbnail thumbnail) {
    if (thumbnail._waiting || thumbnail._done) return;
    thumbnail._waiting = true;
    (thumbnail._image == null ? _quick : _slow).add(thumbnail);
    resume();
  }

  /// The next one that is still shown.
  Thumbnail? _next(Queue<Thumbnail> queue) {
    while (queue.isNotEmpty) {
      final thumbnail = queue.removeFirst();
      if (thumbnail._users > 0) return thumbnail;
      thumbnail._waiting = false;
      _putAway(thumbnail);
    }
    return null;
  }

  Future<void> _loadQuick(Thumbnail thumbnail) async {
    final image = await _orNull(_library.quickThumbnail(thumbnail._photo, thumbnail._width));
    _quickRunning--;
    if (image != null) _ready++;
    _arrived(thumbnail, image);
    // Stays in line, unless this one will do.
    if (thumbnail._done) {
      thumbnail._waiting = false;
      _putAway(thumbnail);
    } else {
      _slow.add(thumbnail);
    }
    resume();
  }

  Future<void> _loadSlow(Thumbnail thumbnail) async {
    final width = thumbnail._width;
    final image = await _orNull(_library.thumbnail(thumbnail._photo, width));
    _slowRunning--;
    if (image != null) _made++;
    thumbnail
      .._tried = width
      .._waiting = false;
    _arrived(thumbnail, image);
    // The photo may be larger by now, after the phone was turned.
    thumbnail._users > 0 ? _load(thumbnail) : _putAway(thumbnail);
    resume();
  }

  static Future<ui.Image?> _orNull(Future<ui.Image?> loading) async {
    try {
      return await loading;
    } catch (_) {
      return null;
    }
  }

  void _arrived(Thumbnail thumbnail, ui.Image? image) {
    _disposed ? image?.dispose() : thumbnail._show(image);
  }

  void _putAway(Thumbnail thumbnail) {
    if (_disposed || thumbnail._waiting || thumbnail._users > 0) return;
    _active.remove(thumbnail._photo.id);
    if (thumbnail._image == null) return;
    _spare[thumbnail._photo.id] = thumbnail;
    _spareBytes += thumbnail._bytes;
    while (_spareBytes > maxSpareBytes) {
      final oldest = _spare.remove(_spare.keys.first)!;
      _spareBytes -= oldest._bytes;
      oldest._image!.dispose();
    }
  }
}
