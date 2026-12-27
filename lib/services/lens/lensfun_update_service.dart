import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../persistence/atomic_file.dart';
import 'lensfun_database.dart';

class LensfunUpdateService {
  static const _versionKey = 'lensfun_db_sha';
  static const _owner = 'lensfun';
  static const _repo = 'lensfun';
  static const _dbPath = 'data/db';

  // ---- Version check ----

  /// SHA of the latest commit to data/db in the Lensfun repository, null on failure.
  static Future<String?> fetchLatestSha() async {
    try {
      final uri = Uri.parse(
        'https://api.github.com/repos/$_owner/$_repo/commits'
        '?path=$_dbPath&per_page=1',
      );
      debugPrint('[LensfunUpdate] GET $uri');
      final resp = await http.get(
        uri,
        headers: {'Accept': 'application/vnd.github+json'},
      );
      if (resp.statusCode != 200) {
        debugPrint('[LensfunUpdate] API returned ${resp.statusCode}');
        return null;
      }
      final list = jsonDecode(utf8.decode(resp.bodyBytes)) as List;
      if (list.isEmpty) {
        debugPrint('[LensfunUpdate] API returned empty list');
        return null;
      }
      final sha = list[0]['sha'] as String?;
      debugPrint('[LensfunUpdate] Latest SHA: $sha');
      return sha;
    } catch (e) {
      debugPrint('[LensfunUpdate] fetchLatestSha error: $e');
      return null;
    }
  }

  // ---- Local version ----

  /// SHA of the downloaded database, null when it was never updated.
  static Future<String?> localSha() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return prefs.getString(_versionKey);
    } catch (e) {
      return null;
    }
  }

  /// Clears the version record once the folder holds the bundled database again.
  static Future<void> clearLocalSha(SharedPreferences prefs) => prefs.remove(_versionKey);

  // ---- Check at startup ----

  /// Downloads a newer database silently. A failure is only logged; the next start tries again.
  static Future<void> autoUpdate() async {
    try {
      final latestSha = await fetchLatestSha();
      if (latestSha == null) {
        debugPrint('[LensfunDB] Startup check: failed to fetch latest SHA');
        return;
      }
      // Releasing the bundled database clears the local version record, so wait before reading it.
      await LensfunDatabase.instance.ensureReleased();
      final current = await localSha();
      if (current == latestSha) {
        debugPrint('[LensfunDB] Startup check: already up to date ($current)');
        return;
      }
      debugPrint('[LensfunDB] Startup check: updating from ${current ?? "none"} to $latestSha');
      if (await downloadAndExtract(latestSha)) {
        LensfunDatabase.instance.invalidate();
        debugPrint('[LensfunDB] Startup check: updated to $latestSha');
      } else {
        debugPrint('[LensfunDB] Startup check: download failed');
      }
    } catch (e) {
      debugPrint('[LensfunDB] Startup check error: $e');
    }
  }

  // ---- Download and extract ----

  /// Downloads the zipball and puts its XML files into the lensfun folder. Returns whether it
  /// succeeded; one unreadable file means none are replaced.
  static Future<bool> downloadAndExtract(String sha) async {
    try {
      final uri = Uri.parse(
        'https://github.com/$_owner/$_repo/archive/$sha.zip',
      );
      final resp = await http.get(uri);
      if (resp.statusCode != 200) {
        debugPrint('[LensfunUpdate] Download returned ${resp.statusCode}');
        return false;
      }

      // Extract only data/db/*.xml.
      final archive = ZipDecoder().decodeBytes(resp.bodyBytes);
      final xmlEntries = <String, List<int>>{}; // filename → bytes

      for (final file in archive.files) {
        if (!file.isFile) continue;
        final parts = file.name.split('/');
        final dbIdx = parts.indexWhere((seg) => seg == 'data');
        if (dbIdx < 0 ||
            dbIdx + 1 >= parts.length ||
            parts[dbIdx + 1] != 'db') {
          continue;
        }
        final filename = parts.last;
        // No `\` or `:` in names from the archive: on Windows they would write to another folder.
        if (!RegExp(r'^[\w.-]+\.xml$').hasMatch(filename)) continue;
        // The largest file today is below 1 MB.
        final bytes = file.size > 64 << 20 ? null : file.readBytes();
        if (bytes == null || getCrc32(bytes) != file.crc32) throw FormatException('Damaged zip entry', filename);
        xmlEntries[filename] = bytes;
      }

      if (xmlEntries.isEmpty) {
        debugPrint('[LensfunUpdate] No XML files found in zip');
        return false;
      }

      final base = await getApplicationSupportDirectory();
      final targetDir = Directory(p.join(base.path, 'lensfun'));
      if (!await targetDir.exists()) {
        await targetDir.create(recursive: true);
      }

      for (final entry in xmlEntries.entries) {
        await AtomicFile.writeBytes(p.join(targetDir.path, entry.key), entry.value);
      }

      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_versionKey, sha);

      debugPrint(
        '[LensfunUpdate] Updated to $sha (${xmlEntries.length} files)',
      );
      return true;
    } catch (e) {
      debugPrint('[LensfunUpdate] downloadAndExtract error: $e');
      return false;
    }
  }
}
