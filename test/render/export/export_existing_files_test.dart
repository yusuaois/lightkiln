// Exporting into a folder that has a file of the same name: the existing bytes stay, the new file
// gets a number, and a cancelled export leaves no file.

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;

import 'package:lightkiln/render/export/exporter.dart';
import 'package:lightkiln/render/graph/shader_registry.dart';

import '../../helpers/render_helpers.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late ShaderRegistry shaders;
  late Directory dir;
  late File photo;
  late Uint8List original;

  setUpAll(() async => shaders = await loadShaderRegistry());

  setUp(() {
    dir = Directory.systemTemp.createTempSync('lightkiln_export_names_');
    photo = File(p.join(dir.path, 'IMG_0001.JPG'));
    original = img.encodeJpg(img.Image(width: 24, height: 16)..clear(img.ColorRgb8(90, 120, 60)));
    photo.writeAsBytesSync(original);
  });
  tearDown(() => dir.deleteSync(recursive: true));

  // Output steps reported by the last export. The encoding step is reported before it starts, and
  // the next checkpoint comes after it.
  var stages = const <String>[];
  Future<File> export({String? outputDir, bool Function()? isCancelled, void Function(double, String)? onProgress}) =>
      Exporter.exportDocument(
        inputPath: photo.path,
        outputDir: outputDir ?? dir.path,
        filenameTemplate: '{name}',
        seq: 0,
        format: ExportFormat.jpeg,
        shaders: shaders,
        document: null,
        onProgress: onProgress,
        isCancelled: isCancelled,
        onManifest: (manifest) => stages = manifest.outputStages,
      );

  List<String> names() => [for (final e in dir.listSync()) p.basename(e.path)]..sort();

  test('template {name} into the folder of the original: the original stays, the result gets a number, and the next export continues the numbering', () async {
    // Same extension as the export. On Windows IMG_0001.jpg is the original itself.
    photo = photo.renameSync(p.join(dir.path, 'IMG_0001.jpg'));
    expect(p.basename((await export()).path), 'IMG_0001_1.jpg');
    expect(photo.readAsBytesSync(), original);
    expect(p.basename((await export()).path), 'IMG_0001_2.jpg');
    expect(photo.readAsBytesSync(), original);
    expect(names(), ['IMG_0001.jpg', 'IMG_0001_1.jpg', 'IMG_0001_2.jpg']);
  });

  test('a JPG from the camera whose name differs only in case is left alone', () async {
    final out = Directory(p.join(dir.path, 'out'))..createSync();
    final camera = File(p.join(out.path, 'IMG_0001.JPG'))..writeAsBytesSync([1, 2, 3]);
    expect(p.basename((await export(outputDir: out.path)).path), 'IMG_0001_1.jpg');
    expect(camera.readAsBytesSync(), [1, 2, 3]);
  }, skip: Platform.isWindows ? false : 'only a case-insensitive file system has this collision');

  test('cancelling after encoding leaves no file', () async {
    // Count back from the last checkpoint: run once without cancelling to find how many checks
    // there are.
    var checks = 0;
    final out = Directory(p.join(dir.path, 'out'))..createSync();
    await export(
      outputDir: out.path,
      isCancelled: () {
        checks++;
        return false;
      },
    );
    out.listSync().single.deleteSync();
    var seen = 0;
    stages = const [];
    await expectLater(
      export(outputDir: out.path, isCancelled: () => ++seen == checks),
      throwsA(isA<ExportCancelledException>()),
    );
    expect(stages, contains('encode:jpg'));
    expect(out.listSync(), isEmpty);
  });
}
