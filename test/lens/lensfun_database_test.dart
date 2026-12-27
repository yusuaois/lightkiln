// Automatic lens correction from end to end with the real database, and reading the database: once
// only, invalidation, damaged files, an empty folder.

import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:lightkiln/core/models/lens_correction_params.dart';
import 'package:lightkiln/services/lens/lens_match.dart';
import 'package:lightkiln/services/lens/lensfun_database.dart';
import 'package:lightkiln/services/lens/lensfun_xml.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../helpers/damage.dart';
import '../helpers/log_lines.dart';

Matcher _near(num want) => closeTo(want, 2e-6);

void main() {
  group('real database', () {
    late final LensfunData db;
    setUpAll(() async => db = await readLensfunDir('assets/lensfun/data/db'));

    LensAutoCorrection? auto(
      String make,
      String model,
      String lens,
      double focal,
      double aperture,
      int width,
      int height,
    ) => autoLensCorrection(
      db,
      cameraMake: make,
      cameraModel: model,
      lensNames: [lens],
      focalLength: focal,
      aperture: aperture,
      width: width,
      height: height,
    );

    // Computed separately with Lensfun's algorithm for commit 698a39ee of the submodule
    // assets/lensfun. Compute them again after an update.
    test('parameters for ten photos', () {
      void check(
        LensAutoCorrection? got,
        String lens, {
        List<double>? distortion,
        (double, double)? ca,
        List<double>? vignetting,
      }) {
        final v = got!.params;
        expect(got.lens, lens);
        expect(v.distortionEnabled, distortion != null, reason: lens);
        final d = distortion ?? const [0, 0, 0, 0, 0, 1];
        final have = [
          v.distortionK1,
          v.distortionK2,
          v.distortionK3,
          v.distortionK4,
          v.distortionK5,
          v.distortionScale,
        ];
        for (final (i, x) in have.indexed) {
          expect(x, _near(d[i]), reason: '$lens distortion $i');
        }
        expect((v.opticalCenterX, v.opticalCenterY), (0.5, 0.5));
        expect(v.enabled, ca != null, reason: lens);
        expect(v.caRed, _near(ca?.$1 ?? 1), reason: lens);
        expect(v.caBlue, _near(ca?.$2 ?? 1), reason: lens);
        expect(v.vignettingEnabled, vignetting != null, reason: lens);
        final w = vignetting ?? const [0, 0, 0];
        expect(v.vignettingK1, _near(w[0]), reason: lens);
        expect(v.vignettingK2, _near(w[1]), reason: lens);
        expect(v.vignettingK3, _near(w[2]), reason: lens);
      }

      check(
        auto('Canon', 'EOS 5D Mark III', 'EF24-105mm f/4L IS USM', 24, 4, 5760, 3840),
        'Canon EF 24-105mm f/4L IS USM',
        distortion: [0.1273881, -0.0923133, 0.0583887, -0.0514154, 0.0186228, 0.9692289],
        ca: (1.0010945, 0.9999963),
        vignetting: [-0.5501153, -0.0769659, -0.0958878],
      );
      check(
        auto('Canon', 'EOS 5D Mark III', 'EF24-105mm f/4L IS USM', 30, 5.6, 3840, 5760),
        'Canon EF 24-105mm f/4L IS USM',
        distortion: [0.0500097, -0.0746292, 0.0585111, -0.0385846, 0.0117047, 0.9930372],
        ca: (1.0008589, 1.0000277),
        vignetting: [-0.6240571, 0.4324953, -0.3852379],
      );
      check(
        auto('Canon', 'EOS 80D', 'EF24-105mm f/4L IS USM', 24, 4, 6000, 4000),
        'Canon EF 24-105mm f/4L IS USM',
        distortion: [0.057908, -0.0361017, 0.030742, -0.0232091, 0.0071274, 0.9851177],
        ca: (1.0011393, 1.0001106),
        vignetting: [-0.2095303, -0.0118329, -0.0072359],
      );
      check(
        auto('Sony', 'ILCE-7M3', 'FE 24-70mm F2.8 GM', 24, 2.8, 6000, 4000),
        'FE 24-70mm f/2.8 GM',
        distortion: [0.0832758, 0.0213553, -0.1147243, 0.0462378, 0.0022118, 0.9758729],
        ca: (1.0001797, 1.0001569),
        vignetting: [-0.5232844, -0.185318, 0.0407912],
      );
      check(
        auto('Fujifilm', 'X-T3', 'XF18-55mmF2.8-4 R LM OIS', 18, 2.8, 6240, 4160),
        'XF18-55mmF2.8-4 R LM OIS',
        distortion: [0.024047, 0.2233179, -0.2490025, 0.0641992, 0.0121441, 0.9785723],
        ca: (1.0002542, 1.0002057),
        vignetting: [-0.9520073, 0.829836, -0.4442509],
      );
      check(
        auto('Olympus', 'E-M1 Mark II', 'OLYMPUS M.12-40mm F2.8', 12, 2.8, 5184, 3888),
        'Olympus M.Zuiko Digital ED 12-40mm f/2.8 Pro',
        distortion: [0.1381489, 0.0541436, -0.1006113, 0.0036896, 0.0149351, 0.9503817],
        ca: (1.0002224, 1.0000807),
        vignetting: [-0.1437075, -0.5590907, 0.2148849],
      );
      check(
        auto('Ricoh', 'GR III', 'GR LENS 18.3mm F2.8', 18.3, 2.8, 6000, 4000),
        'Ricoh GR III & compatibles + GW-4',
        distortion: [0.0242663, 0.017005, -0.0590899, 0.0288933, -0.0022476, 0.9924495],
        ca: (1.0002833, 0.9999384),
        vignetting: [-1.3686868, 0.8580818, -0.2257644],
      );
      check(
        auto('Pentax', 'K-3', 'smc PENTAX-DA 18-135mm F3.5-5.6 ED AL [IF] DC WR', 18, 0, 6016, 4000),
        'smc Pentax-DA 18-135mm f/3.5-5.6 ED AL IF DC WR',
        distortion: [0.1396007, -0.1230921, 0.0476309, -0.0325443, 0.0136103, 0.9686642],
        ca: (1.0003855, 1.0005878),
      );
      check(
        auto('Canon', 'EOS 5D Mark III', 'EF50mm f/1.4 USM', 0, 1.4, 5760, 3840),
        'Canon EF 50mm f/1.4 USM',
        distortion: [0.0249873, -8.81e-05, -0.0112645, 0.0107693, -0.0036963, 0.9926167],
        ca: (1.0001179, 1.0001909),
        vignetting: [-1.677597, 1.5027115, -0.6112272],
      );
      expect(auto('Canon', 'EOS 5D Mark III', 'EF24-105mm f/4L IS USM', 0, 4, 5760, 3840), isNull);
    });

    test('unknown cameras and lenses give null without throwing', () {
      for (final (model, lens, focal) in const [
        ('ILCE-7M3', '', 50.0),
        ('EOS 5D Mark III', '0.0mm f/0.0', 50.0),
        ('ILCE-7M3', 'DT 0mm F0 SAM', 50.0),
        ('ILCE-7M3', '----', 50.0),
        ('EOS 5D Mark III', 'EF24-105mm f/4L IS USM', 0.0),
        ('no such camera', 'EF24-105mm f/4L IS USM', 24.0),
        ('', '', 0.0),
      ]) {
        expect(
          auto(model.startsWith('EOS') ? 'Canon' : 'Sony', model, lens, focal, 4, 6000, 4000),
          isNull,
          reason: '$model "$lens" $focal',
        );
      }
    });
  });

  group('reading the database', () {
    late Directory dir;
    setUp(() => dir = Directory.systemTemp.createTempSync('lightkiln_lens_db_'));
    tearDown(() => dir.deleteSync(recursive: true));

    void write(String name, String lens, {String mount = 'Test'}) => File(p.join(dir.path, name)).writeAsStringSync('''
<lensdatabase version="2">
  <mount><name>$mount</name></mount>
  <camera><maker>Acme</maker><model>One</model><mount>$mount</mount><cropfactor>1</cropfactor></camera>
  <lens>
    <maker>Acme</maker><model>$lens</model><mount>$mount</mount><cropfactor>1</cropfactor>
    <calibration><distortion model="poly3" focal="50" k1="-0.02"/></calibration>
  </lens>
</lensdatabase>
''');

    Future<LensAutoCorrection?> auto(LensfunDatabase db, String lens, {String camera = 'One'}) => db.auto(
      cameraMake: 'Acme',
      cameraModel: camera,
      lensNames: [lens],
      focalLength: 50,
      aperture: 4,
      width: 6000,
      height: 4000,
    );

    test('two requests at once read it once, and after invalidation the replaced file is read', () async {
      write('a.xml', 'Acme 50mm f/2');
      var reads = 0;
      final db = LensfunDatabase.forTest(
        dir.path,
        read: (d) {
          reads++;
          return readLensfunDir(d);
        },
      );
      final both = await Future.wait([auto(db, 'Acme 50mm f/2'), auto(db, 'no such lens')]);
      expect(both[0]?.lens, 'Acme 50mm f/2');
      expect(both[1], isNull);
      await auto(db, 'Acme 50mm f/2');
      expect(reads, 1);

      write('a.xml', 'Acme 50mm f/1.4');
      expect(await auto(db, 'Acme 50mm f/1.4'), isNull, reason: 'still the one already read');
      db.invalidate();
      expect((await auto(db, 'Acme 50mm f/1.4'))?.lens, 'Acme 50mm f/1.4');
      expect(reads, 2);
    });

    test('the log says which lens was found, or what the database lacks', () async {
      write('a.xml', 'Acme 50mm f/2');
      final db = LensfunDatabase.forTest(dir.path);
      final lines = await logLines(() async {
        await auto(db, 'Acme 50mm f/2');
        await auto(db, 'Other 50mm f/2');
        await auto(db, '', camera: 'Two');
      });
      expect(lines, [
        '[LensfunDB] Acme 50mm f/2 at 50.0 mm, f/4.0 on Acme One: found "Acme 50mm f/2", distortion',
        '[LensfunDB] Other 50mm f/2 at 50.0 mm, f/4.0 on Acme One: no profile of the lens for this camera',
        '[LensfunDB] no lens name at 50.0 mm, f/4.0 on Acme Two: the camera is not in the database',
      ]);
    });

    test('a damaged file is skipped and the others work; only when all are damaged does it throw', () async {
      File(p.join(dir.path, '0.xml')).writeAsStringSync('<lensdatabase><lens>');
      write('a.xml', 'Acme 50mm f/2');
      File(p.join(dir.path, 'notes.txt')).writeAsStringSync('not xml');
      final data = await readLensfunDir(dir.path);
      expect(data.lenses, hasLength(1));
      expect(data.skipped, hasLength(1));
      expect(data.skipped.single, startsWith('0.xml'));
      expect((await auto(LensfunDatabase.forTest(dir.path), 'Acme 50mm f/2'))?.lens, 'Acme 50mm f/2');

      File(p.join(dir.path, 'a.xml')).writeAsStringSync('');
      await expectLater(auto(LensfunDatabase.forTest(dir.path), 'x'), throwsA(isA<FileSystemException>()));
    });

    test('an empty folder gives none, and files added later are found without invalidation', () async {
      final db = LensfunDatabase.forTest(dir.path);
      expect(await auto(db, 'Acme 50mm f/2'), isNull);
      write('a.xml', 'Acme 50mm f/2');
      expect((await auto(db, 'Acme 50mm f/2'))?.lens, 'Acme 50mm f/2');
      expect((await LensfunDatabase.forTest(p.join(dir.path, 'missing')).load()).lenses, isEmpty);
    });

    test('invalidated during a read: the failure of the old read does not clear the new one', () async {
      write('a.xml', 'Acme 50mm f/2');
      final old = Completer<LensfunData>();
      var reads = 0;
      final db = LensfunDatabase.forTest(
        dir.path,
        read: (d) {
          reads++;
          return reads == 1 ? old.future : readLensfunDir(d);
        },
      );
      final first = expectLater(auto(db, 'Acme 50mm f/2'), throwsStateError);
      await pumpEventQueue();
      db.invalidate();
      expect((await auto(db, 'Acme 50mm f/2'))?.lens, 'Acme 50mm f/2');
      old.completeError(StateError('unreadable'));
      await first;
      await pumpEventQueue();
      await auto(db, 'Acme 50mm f/2');
      expect(reads, 2);
    });

    test('a failed read is tried again next time', () async {
      write('a.xml', 'Acme 50mm f/2');
      var reads = 0;
      final db = LensfunDatabase.forTest(
        dir.path,
        read: (d) => ++reads == 1 ? Future.error(StateError('unreadable')) : readLensfunDir(d),
      );
      await expectLater(auto(db, 'Acme 50mm f/2'), throwsStateError);
      expect((await auto(db, 'Acme 50mm f/2'))?.lens, 'Acme 50mm f/2');
    });

    test('invalid numbers: what cannot be computed is not corrected, and all parameters are finite', () async {
      const lens = '<lens><maker>Acme</maker><model>Acme 24-70mm f/2</model><mount>Test</mount>'
          '<cropfactor>1</cropfactor><aspect-ratio>3:2</aspect-ratio><calibration>'
          '<distortion model="ptlens" focal="24" a="0.01" b="-0.03" c="0.02"/>'
          '<distortion model="ptlens" focal="70" a="0.002" b="-0.003" c="0.001"/>'
          '<tca model="poly3" focal="24" vr="1.0003" vb="1.0001" br="0.0001" cr="0.0002"/>'
          '<tca model="poly3" focal="70" vr="1.0003" vb="1.0001"/>'
          '<vignetting model="pa" focal="24" aperture="2.8" distance="10" k1="-0.5" k2="0.1" k3="-0.1"/>'
          '<vignetting model="pa" focal="70" aperture="2.8" distance="10" k1="-0.4" k2="0.1" k3="-0.1"/>'
          '</calibration></lens>';
      write('a.xml', 'Acme 50mm f/2');
      final file = File(p.join(dir.path, 'a.xml'));
      final text = file.readAsStringSync().replaceFirst(RegExp('<lens>.*</lens>', dotAll: true), lens);
      Future<LensCorrectionParams?> read(String xml, [double focal = 35]) async {
        file.writeAsStringSync(xml);
        return autoLensCorrection(
          await readLensfunDir(dir.path),
          cameraMake: 'Acme',
          cameraModel: 'One',
          lensNames: const ['Acme 24-70mm f/2'],
          focalLength: focal,
          aperture: 4,
          width: 6000,
          height: 4000,
        )?.params;
      }

      final good = (await read(text))!;
      expect((good.enabled, good.distortionEnabled, good.vignettingEnabled), (true, true, true));
      for (final value in ['0', '1e999', 'NaN', '1e308']) {
        final got = (await read(text.replaceAll('vr="1.0003"', 'vr="$value"')))!;
        expect((got.enabled, got.distortionEnabled, got.vignettingEnabled), (false, true, true), reason: value);
      }
      final random = math.Random(3);
      for (var i = 0; i < 400; i++) {
        final LensCorrectionParams? got;
        try {
          got = await read(damagedText(random, text), const [24.0, 35.0, 0.0][i % 3]);
        } on FileSystemException {
          continue;
        }
        if (got == null) continue;
        final numbers = [
          got.caRed, got.caBlue, got.distortionScale, got.distortionK1, got.distortionK2, got.distortionK3, //
          got.distortionK4, got.distortionK5, got.vignettingK1, got.vignettingK2, got.vignettingK3,
        ];
        expect(numbers.every((v) => v.isFinite), isTrue, reason: '$i: $numbers');
      }
    });

    test('a lens with only one kind of calibration: the other two are off and neutral', () async {
      write('a.xml', 'Acme 50mm f/2');
      final got = (await auto(LensfunDatabase.forTest(dir.path), 'Acme 50mm f/2'))!.params;
      expect(got.distortionEnabled, isTrue);
      expect(got.distortionK1, isNot(0));
      expect(
        got.copyWith(
          distortionEnabled: false,
          distortionK1: 0,
          distortionK2: 0,
          distortionK3: 0,
          distortionK4: 0,
          distortionK5: 0,
          distortionScale: 1,
        ),
        LensCorrectionParams.neutral,
      );
    });
  });
}
