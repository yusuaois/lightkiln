// Compares pixels bit for bit before and after a change of the renderer: run once before the change
// to record every document and once after it.
//
//   LIGHTKILN_BASELINE=<file>  Writes the hashes if the file does not exist, otherwise compares with
//                          it. Skipped without this variable.
// The hashes depend on the machine and the Flutter version, so compare only on the same machine and
// do not commit the file.
import 'dart:io';
import 'dart:ui' as ui;

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/render/graph/v2/doc_executor.dart';
import 'package:lightkiln/render/graph/v2/doc_graph.dart';
import 'package:lightkiln/render/graph/v2/doc_purposes.dart';
import 'package:lightkiln/render/source_pixels.dart';

import '../../helpers/doc_v2_samples.dart';
import '../../helpers/random_session.dart';
import '../../helpers/render_helpers.dart';

const int kW = 768, kH = 512;

void main() {
  final path = Platform.environment['LIGHTKILN_BASELINE'];

  test('every document has the recorded pixels', () async {
    final shaders = await loadShaderRegistry();
    final image = await photoLikeSource(kW, kH, sensorNoise: 4);
    final bytes = (await image.toByteData())!.buffer.asUint8List();
    final pixels = SourcePixels.copyOf(bytes, kW, kH);
    final whole = CanonicalSource(image, sourceOf(kW, kH));
    // The source has only a small image, and finer levels are uploaded from the full-size pixels.
    final small = await photoLikeSource(kW ~/ 2, kH ~/ 2);
    final tiled = CanonicalSource(small, sourceOf(kW, kH), pixels: pixels);
    addTearDown(() {
      image.dispose();
      small.dispose();
      pixels.release();
      DocGraphBuilder.debugEdgeRefine = false;
    });
    final hashes = <String>[];

    Future<void> render(
      String name,
      EditDocument doc,
      DocPurpose purpose, {
      CanonicalSource? source,
      int? lod,
      NodeId? mask,
    }) async {
      final r = await DocRenderExecutor(shaders).render(
        DocRenderRequest(document: doc, purpose: purpose, source: source ?? whole, outputLod: lod, maskLocal: mask),
      );
      final data = await r.image.toByteData(format: ui.ImageByteFormat.rawRgba);
      hashes.add('$name ${purpose.name} ${lod ?? '-'} ${r.image.width}x${r.image.height} ${sha1.convert(data!.buffer.asUint8List())}');
      r.dispose();
    }

    DocGraphBuilder.debugEdgeRefine = true;
    for (final MapEntry(key: name, value: doc) in {...sampleDocs(kW, kH), ...historyRestoreDocs(kW, kH)}.entries) {
      await render(name, doc, DocPurpose.export);
      await render(name, doc, DocPurpose.viewport, lod: 1);
      await render('$name/tiled', doc, DocPurpose.viewport, lod: 0, source: tiled);
      if (doc.locals.isNotEmpty) await render(name, doc, DocPurpose.maskView, lod: 0, mask: doc.locals.last.id);
      if (doc.retouch.layers.isNotEmpty) await render(name, doc, DocPurpose.samGuide);
    }
    DocGraphBuilder.debugEdgeRefine = false;
    for (var seed = 1; seed <= 3; seed++) {
      final session = RandomEditSession(seed, EditDocument(source: sourceOf(kW, kH)), w: kW, h: kH, componentKinds: 6, strokeEdits: true);
      for (var i = 0; i < 40; i++) {
        session.step();
        if (i % 4 == 3) await render('random$seed/$i', session.doc, DocPurpose.viewport, lod: i % 8 == 3 ? 0 : 1);
      }
    }

    final file = File(path!);
    if (!file.existsSync()) {
      file.writeAsStringSync('${hashes.join('\n')}\n');
      // ignore: avoid_print
      print('${hashes.length} hashes written to $path');
      return;
    }
    expect(hashes, file.readAsLinesSync());
  }, skip: path == null ? 'runs only when LIGHTKILN_BASELINE is set' : null, timeout: const Timeout(Duration(minutes: 10)));
}
