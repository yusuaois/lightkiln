import 'dart:async';
import 'dart:io';
import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/foundation.dart';
import 'package:watcher/watcher.dart';

import '../../core/constants/raw_formats.dart';
import '../debug/file_facts.dart';
import '../permission/storage_permission_service.dart';
import 'tether_inbox.dart';

// Watches a folder for new photos.
class TetherWatcher {
  final String watchPath;
  final Set<String> _seen = {};
  StreamSubscription? _sub;
  final StreamController<File> _controller = StreamController<File>.broadcast();
  bool _isRunning = false;

  TetherWatcher(this.watchPath);

  Stream<File> get onShot => _controller.stream;
  bool get isRunning => _isRunning;

  Future<void> start() async {
    if (_isRunning) return;

    if (Platform.isAndroid) {
      bool granted = await _requestAndroidPermission();
      if (!granted) {
        debugPrint('[Tether] cannot watch the folder: no access to files');
        throw Exception(tr('tetherPermissionDenied'));
      }
    }

    final dir = Directory(watchPath);
    if (!await dir.exists()) {
      debugPrint('[Tether] cannot watch the folder: it does not exist${unusualPath(watchPath)}');
      throw Exception(tr('tetherFolderNotExist', args: [watchPath]));
    }

    // Remember existing RAW files.
    await for (final entity in dir.list(recursive: false)) {
      if (entity is File && RawFormats.isSupported(entity.path)) {
        _seen.add(entity.path);
      }
    }

    final watcher = DirectoryWatcher(watchPath);
    _sub = watcher.events.listen(_onEvent);
    _isRunning = true;
    // Files that appear before it is ready count as existing and are never reported, so wait for
    // it. In a huge folder, do not wait forever.
    await watcher.ready.timeout(
      const Duration(seconds: 5),
      onTimeout: () => debugPrint('[Tether] failed to list the folder within 5 s'),
    );
    debugPrint('[Tether] watching a folder with ${_seen.length} photos${unusualPath(watchPath)}');
  }

  Future<bool> _requestAndroidPermission() async {
    // The same "All files access" as for importing.
    return StoragePermissionService.requestAllFilesAccess();
  }

  Future<void> _onEvent(WatchEvent ev) async {
    if (ev.type != ChangeType.ADD && ev.type != ChangeType.MODIFY) return;
    if (!RawFormats.isSupported(ev.path) || _seen.contains(ev.path)) return;
    if (TetherInbox.contains(watchPath, ev.path)) return;

    final file = File(ev.path);
    final stable = await _waitUntilStable(file);
    if (!stable) {
      debugPrint('[Tether] left out ${logName(ev.path)}: it is gone or did not stop growing within 8 s');
      return;
    }
    if (_seen.contains(ev.path)) return; // check again after the wait

    _seen.add(ev.path);
    if (!_controller.isClosed) _controller.add(file);
  }

  /// Polls until the size stops changing, which means the file is complete.
  Future<bool> _waitUntilStable(File f, {int maxAttempts = 40}) async {
    int? lastSize;
    int stableCount = 0;
    for (int i = 0; i < maxAttempts; i++) {
      try {
        if (!await f.exists()) return false;
        final size = await f.length();
        if (size > 0 && lastSize == size) {
          if (++stableCount >= 3) return true;
        } else {
          stableCount = 0;
        }
        lastSize = size;
      } catch (_) {} // may be incomplete, retry silently
      await Future.delayed(const Duration(milliseconds: 200));
    }
    return false;
  }

  Future<void> stop() async {
    if (!_isRunning) return;
    _isRunning = false;
    await _sub?.cancel();
    _sub = null;
    _seen.clear();
  }

  void dispose() {
    stop();
    _controller.close();
  }
}
