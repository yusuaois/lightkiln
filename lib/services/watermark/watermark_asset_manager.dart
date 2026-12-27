import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../../utils/documents_folder.dart';

/// Custom watermark images of the user, in `Lightkiln/custom_watermarks/`: png, webp, jpg.
class WatermarkAssetManager {
  WatermarkAssetManager._();

  static String? _dir;

  /// The folder of the custom images, created when missing.
  static Future<String> get dir async {
    if (_dir != null) return _dir!;
    final appDir = await documentsFolder();
    _dir = p.join(appDir.path, 'Lightkiln', 'custom_watermarks');
    await Directory(_dir!).create(recursive: true);
    return _dir!;
  }

  static const _allowedExtensions = ['png', 'webp', 'jpg', 'jpeg'];

  /// Opens a file picker with the title [dialogTitle] and copies the image to the folder. Returns
  /// the file name, null on failure.
  static Future<String?> pickAndSaveCustomImage(String dialogTitle) async {
    try {
      final result = await FilePicker.pickFiles(
        dialogTitle: dialogTitle,
        type: FileType.custom,
        allowedExtensions: _allowedExtensions,
      );
      if (result == null || result.files.isEmpty) return null;

      final srcPath = result.files.first.path;
      if (srcPath == null) return null;

      final srcFile = File(srcPath);
      if (!await srcFile.exists()) return null;

      final base = await dir;
      final ext = p.extension(srcPath);
      // A timestamp in the name avoids conflicts.
      final name = p.basenameWithoutExtension(srcPath);
      final stamp = DateTime.now().millisecondsSinceEpoch;
      final destName = '${name}_$stamp$ext';
      final destPath = p.join(base, destName);

      await srcFile.copy(destPath);
      return destName; // name only, [dir] gives the folder
    } catch (e) {
      debugPrint('[WatermarkAsset] pickAndSave failed: $e');
      return null;
    }
  }

  /// Lists all custom images.
  static Future<List<String>> listCustomImages() async {
    try {
      final base = await dir;
      final d = Directory(base);
      if (!await d.exists()) return [];
      final entries = await d.list().toList();
      return entries.whereType<File>().map((f) => p.basename(f.path)).where((
        name,
      ) {
        final ext = p.extension(name).toLowerCase().replaceFirst('.', '');
        return _allowedExtensions.contains(ext);
      }).toList();
    } catch (e) {
      debugPrint('[WatermarkAsset] listCustomImages failed: $e');
      return [];
    }
  }

  /// Deletes a custom image.
  static Future<bool> deleteCustomImage(String filename) async {
    try {
      final base = await dir;
      final file = File(p.join(base, filename));
      if (await file.exists()) {
        await file.delete();
        return true;
      }
      return false;
    } catch (e) {
      debugPrint('[WatermarkAsset] deleteCustomImage failed: $e');
      return false;
    }
  }

  /// Returns the absolute path of a custom image.
  static Future<String?> resolveFilePath(String filename) async {
    try {
      final base = await dir;
      final filePath = p.join(base, filename);
      final file = File(filePath);
      if (await file.exists()) return filePath;
      return null;
    } catch (e) {
      debugPrint('[WatermarkAsset] resolveFilePath failed: $e');
      return null;
    }
  }

  /// Reads a custom image.
  static Future<Uint8List?> readImageBytes(String filename) async {
    try {
      final filePath = await resolveFilePath(filename);
      if (filePath == null) return null;
      return await File(filePath).readAsBytes();
    } catch (e) {
      debugPrint('[WatermarkAsset] readImageBytes "$filename" failed: $e');
      return null;
    }
  }
}
