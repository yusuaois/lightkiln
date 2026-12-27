import 'dart:async';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../../persistence/codec_v2/sidecar_v2_io.dart';
import '../../persistence/new_file.dart';

/// Inbox for tethered downloads: the download process (`gphoto2`, `lightkiln_camera`) saves only here,
/// and finished files are moved to the destination folder.
///
/// Saving directly to the destination, `gphoto2` stops at an existing name to ask about
/// overwriting. Nobody answers, so no more photos are downloaded. Answering "no" for it counts as
/// saved, and a camera that keeps no copy deletes the photo. The inbox starts empty, so the
/// question never comes, and [NewFile] claims names without overwriting.
///
/// A download is first named `tmpfile…` and then renamed in the same folder, so a file with its
/// final name is complete.
class TetherInbox {
  TetherInbox({required this.path, required this.destination, this.onSaved, this.onError});

  /// The inbox.
  final String path;

  /// The folder the photos end up in.
  final String destination;

  /// Called for each moved photo with its new path.
  final void Function(String path)? onSaved;

  /// Called when a file cannot be moved. It stays in the inbox for the next sweep, and each reason
  /// is reported once.
  final void Function(FileSystemException error)? onError;

  /// No leading dot: after a forced exit the user must be able to find the photos, which may be
  /// gone from the camera.
  static final _name = RegExp(r'^lightkiln-in-\d+-\d+$');
  static const _partPrefix = 'tmpfile';

  Map<String, int> _sizes = const {};
  final _reported = <Object>{};
  Future<void>? _sweeping;

  /// Creates an empty inbox below [destination].
  static Future<TetherInbox> open(
    String destination, {
    required DateTime now,
    void Function(String path)? onSaved,
    void Function(FileSystemException error)? onError,
  }) async {
    for (var time = now; ; time = time.add(const Duration(seconds: 1))) {
      final dir = Directory(p.join(destination, _nameAt(time)));
      if (await dir.exists()) continue;
      await dir.create();
      return TetherInbox(path: dir.path, destination: destination, onSaved: onSaved, onError: onError);
    }
  }

  static String _nameAt(DateTime t) {
    String pad(int v) => '$v'.padLeft(2, '0');
    return 'lightkiln-in-${t.year}${pad(t.month)}${pad(t.day)}-${pad(t.hour)}${pad(t.minute)}${pad(t.second)}';
  }

  /// Whether [path] is in an inbox below [root]. A watcher of [root] ignores it, since the file
  /// appears again once moved.
  static bool contains(String root, String path) {
    final parts = p.split(p.relative(path, from: root));
    return parts.length > 1 && _name.hasMatch(parts.first);
  }

  /// Moves files with the same size in two sweeps in a row. Returns the running sweep when there is
  /// one.
  Future<void> sweep() => _sweeping ??= _sweep(finished: false).whenComplete(() => _sweeping = null);

  /// Call after the download process has exited: moves what is left, deletes incomplete files (the
  /// camera still has them) and removes the inbox when it is empty.
  Future<void> close() async {
    await _sweeping;
    await _sweep(finished: true);
    await _cleanUp();
  }

  /// Moves complete files out of inboxes left by a forced exit.
  ///
  /// Incomplete files and empty folders are deleted only after a day without changes, because
  /// another running instance may be using them.
  Future<void> recoverOthers({required DateTime now}) async {
    await for (final dir in Directory(destination).list()) {
      if (dir is! Directory || !_name.hasMatch(p.basename(dir.path)) || p.equals(dir.path, path)) continue;
      // Read first: moving files out changes the modification time.
      final idle = now.difference((await dir.stat()).modified);
      final other = TetherInbox(path: dir.path, destination: destination, onSaved: onSaved, onError: onError);
      await other._sweep(finished: true);
      if (idle > const Duration(days: 1)) await other._cleanUp();
    }
  }

  Future<void> _sweep({required bool finished}) async {
    final sizes = <String, int>{};
    var failed = false;
    for (final file in await _files()) {
      final name = p.basename(file.path);
      if (name.startsWith(_partPrefix)) continue;
      try {
        final size = sizes[name] = await file.length();
        if (finished || _sizes[name] == size) await _move(file, name);
      } on FileSystemException catch (e) {
        // Gone: another instance moved it.
        if (!await file.exists()) continue;
        failed = true;
        if (_reported.add(e.osError?.errorCode ?? e.message)) onError?.call(e);
      }
    }
    _sizes = sizes;
    if (!failed) _reported.clear();
  }

  Future<List<File>> _files() async {
    try {
      return await Directory(path).list().where((e) => e is File).cast<File>().toList();
    } on FileSystemException {
      return const [];
    }
  }

  Future<void> _move(File file, String name) async {
    if (await _sameContent(file, File(p.join(destination, name)))) {
      await file.delete();
      return;
    }
    final extension = p.extension(name);
    final saved = await NewFile.create(
      dir: destination,
      base: p.basenameWithoutExtension(name),
      extension: extension.isEmpty ? '' : extension.substring(1),
      // A name also counts as taken when a sidecar for it exists, or the new photo would start with
      // the edits of another.
      isTaken: (path) => File(SidecarV2Io.sidecarPath(path)).exists(),
      // Only the rename: when this throws, the claimed file is deleted. If anything threw after a
      // successful rename, that would delete the photo, which the camera may no longer have.
      write: (claimed) => file.rename(claimed.path),
    );
    onSaved?.call(saved.path);
  }

  static Future<bool> _sameContent(File a, File b) async {
    if (!await b.exists() || await a.length() != await b.length()) return false;
    const chunk = 1 << 20;
    final x = await a.open();
    try {
      final y = await b.open();
      try {
        while (true) {
          final p = await x.read(chunk);
          final q = await y.read(chunk);
          if (p.length != q.length) return false;
          if (p.isEmpty) return true;
          for (var i = 0; i < p.length; i++) {
            if (p[i] != q[i]) return false;
          }
        }
      } finally {
        await y.close();
      }
    } finally {
      await x.close();
    }
  }

  Future<void> _cleanUp() async {
    try {
      for (final file in await _files()) {
        if (p.basename(file.path).startsWith(_partPrefix)) await file.delete();
      }
      // Not recursive: with files left inside, the deletion fails and the folder stays.
      await Directory(path).delete();
    } on FileSystemException {
      // Kept, and cleaned up on the next connection to the same folder.
    }
  }
}
