// 导出到已有同名文件的文件夹：已有的字节不变，新的加序号；取消不留文件

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;

import 'package:e4pix/render/export/exporter.dart';
import 'package:e4pix/render/graph/shader_registry.dart';

import '../../helpers/render_helpers.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late ShaderRegistry shaders;
  late Directory dir;
  late File photo;
  late Uint8List original;

  setUpAll(() async => shaders = await loadShaderRegistry());

  setUp(() {
    dir = Directory.systemTemp.createTempSync('e4pix_export_names_');
    photo = File(p.join(dir.path, 'IMG_0001.JPG'));
    original = img.encodeJpg(img.Image(width: 24, height: 16)..clear(img.ColorRgb8(90, 120, 60)));
    photo.writeAsBytesSync(original);
  });
  tearDown(() => dir.deleteSync(recursive: true));

  // 最近一次导出报上来的输出步骤。编码之前报，报完到编码之后才有下一个检查点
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

  test('模板 {name}、存回原图的文件夹：原图不变，结果加序号，再导出一次接着往下排', () async {
    // 扩展名和导出的一样；IMG_0001.jpg 在 Windows 上就是原图自己
    photo = photo.renameSync(p.join(dir.path, 'IMG_0001.jpg'));
    expect(p.basename((await export()).path), 'IMG_0001_1.jpg');
    expect(photo.readAsBytesSync(), original);
    expect(p.basename((await export()).path), 'IMG_0001_2.jpg');
    expect(photo.readAsBytesSync(), original);
    expect(names(), ['IMG_0001.jpg', 'IMG_0001_1.jpg', 'IMG_0001_2.jpg']);
  });

  test('文件夹里有相机的同名 JPG（只差大小写）：它不变', () async {
    final out = Directory(p.join(dir.path, 'out'))..createSync();
    final camera = File(p.join(out.path, 'IMG_0001.JPG'))..writeAsBytesSync([1, 2, 3]);
    expect(p.basename((await export(outputDir: out.path)).path), 'IMG_0001_1.jpg');
    expect(camera.readAsBytesSync(), [1, 2, 3]);
  }, skip: Platform.isWindows ? false : '只有不分大小写的文件系统才会撞上');

  test('编码之后取消：没有留下文件', () async {
    // 从最后一个检查点往前数：先不取消跑一遍，数出检查了几次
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
