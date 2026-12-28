// The log that goes out with feedback: user names, paths, file names, keys, addresses, serial
// numbers, owner names, GPS and mail addresses are removed, and everything else is unchanged.
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lightkiln/services/debug/file_facts.dart';
import 'package:lightkiln/services/feedback/log_redactor.dart';

void main() {
  String redact(String s, {List<String> secrets = const [], List<String> addresses = const [], List<String> names = const []}) =>
      LogRedactor(secrets: secrets, addresses: addresses, names: names).apply(s);

  group('paths', () {
    for (final (what, input, expected) in [
      ('Windows', r'[HDR] Saved C:\Users\Bob\Pictures\DSC01234.jpg', '[HDR] Saved <file 1>.jpg'),
      ('Windows, forward slashes', 'C:/Users/Bob/DSC01234.ARW: bad', '<file 1>.arw: bad'),
      ('Windows, escaped', r'path = C:\\Users\\Bob\\a.ARW', 'path = <file 1>.arw'),
      ('with spaces, parentheses and dots', r'x (C:\Users\Bob Smith\My.Trip 2024\DSC (1).final.ARW)', 'x (<file 1>.arw)'),
      ('with Chinese characters', r'[Sidecar] D:\照片\小明 婚礼\图 1.ARW：坏了', '[Sidecar] <file 1, non-ASCII>.arw：坏了'),
      ('with an apostrophe', r"open 'C:\Users\Bob\Bob's photo.CR3' (OS Error: 2)", "open '<file 1>.cr3' (OS Error: 2)"),
      ('network location', r'\\nas\bob\2024\a.NEF is gone', '<file 1>.nef is gone'),
      ('long path prefix', r'\\?\C:\Users\Bob\a.NEF is gone', '<file 1>.nef is gone'),
      ('Android', '[Sidecar] skipped writing /storage/emulated/0/DCIM/Bob/IMG_1.dng: read-only', '[Sidecar] skipped writing <file 1>.dng: read-only'),
      ('Android, without a space before it', 'path:/storage/emulated/0/DCIM/IMG_1.dng', 'path:<file 1>.dng'),
      ('folder of the app on Android', '/data/user/0/com.lightkiln.lightkiln/files/luts/bob.cube', '<file 1>.cube'),
      ('Linux', '/home/bob/a b/c.raf not found', '<file 1>.raf not found'),
      ('external drive on macOS', '/Volumes/Bob SSD/c.raf not found', '<file 1>.raf not found'),
      ('content://', 'open content://media/external/images/media/1000012345 failed', 'open <path 1> failed'),
      ('file://', 'file:///home/bob/a.jpg failed', '<file 1>.jpg failed'),
      ('file://, Windows', 'file:///C:/Users/Bob/a.jpg failed', '<file 1>.jpg failed'),
      ('folder, up to the end of the line', '[Tether] Starting session: C:\\Users\\Bob Smith\\Tether shots\nnext', '[Tether] Starting session: <path 1>\nnext'),
      ('folder name with a dot, not taken for an extension', '/home/bob/Bob.Smith', '<path 1>'),
      ('folder in quotes', r"path = 'C:\Users\Bob\x' (OS Error: 5)", "path = '<path 1>' (OS Error: 5)"),
      ('two in a line', r'moved C:\Users\Bob\in to D:\Bob\out', 'moved <path 1><path 2>'),
      ('two in a line, Android', 'the original file of /storage/a/x.ARW is unreadable and was renamed to /storage/a/x.ARW.lightkiln.json.bak',
        'the original file of <file 1>.arw is unreadable and was renamed to <file 1>.arw.lightkiln.json.bak'),
    ]) {
      test(what, () => expect(redact(input), expected));
    }

    test('a photo always gets the same number, and so do its RAW, JPG and edit file', () {
      final r = LogRedactor();
      expect(r.apply(r'C:\a\DSC1.ARW'), '<file 1>.arw');
      expect(r.apply(r'C:\a\DSC2.ARW'), '<file 2>.arw');
      expect(r.apply('(DSC1.ARW)'), '(<file 1>.arw)');
      expect(r.apply(r'C:\a\DSC1.JPG'), '<file 1>.jpg');
      expect(r.apply(r'C:\a\DSC2.ARW.lightkiln.json'), '<file 2>.arw.lightkiln.json');
      expect(r.apply(r'C:\a\DSC2.ARW.e4pix.json'), '<file 2>.arw.e4pix.json');
      expect(r.apply('DSC2.ARW.e4pix.json missing'), '<file 2>.arw.e4pix.json missing');
    });
  });

  group('file names without a path', () {
    for (final (what, input, expected) in [
      ('photo', 'cannot decode 小明.ARW today', 'cannot decode <file 1, non-ASCII>.arw today'),
      ('in parentheses, with spaces and parentheses', '[RawBridge] full: 812ms (My photo (2).ARW)', '[RawBridge] full: 812ms (<file 1>.arw)'),
      ('in quotes', 'readImageBytes "Bob logo.png" failed', 'readImageBytes "<file 1>.png" failed'),
      ('from a camera', 'lightkiln_camera: Saving file as _BOB1234.NEF', 'lightkiln_camera: Saving file as <file 1>.nef'),
      ('pictures in the assets do not count', 'assets/borders/logos/light/canon.png', 'assets/borders/logos/light/canon.png'),
    ]) {
      test(what, () => expect(redact(input), expected));
    }
  });

  group('keys', () {
    const key = 'my-very-own.key';
    for (final (what, input, expected) in [
      ('a stored one, verbatim', 'bad key $key!', 'bad key <key>!'),
      ('organization', 'Rate limit reached in organization org-Ab1Cd2Ef3Gh4Ij5Kl6Mn7Op8 on', 'Rate limit reached in organization org-<key> on'),
      ('OpenAI style', 'Incorrect API key provided: sk-proj-ab12****wxyz. You can', 'Incorrect API key provided: <key> You can'),
      ('Google', 'key AIzaSyA1234567890abcdef is invalid', 'key <key> is invalid'),
      ('Google, newer', 'key AQ.Ab8Rx-Kq_Lm-NoPqRs-Tu is invalid', 'key <key> is invalid'),
      ('id and secret', 'key 0123456789abcdef0123456789abcdef.AbCdEfGhIjKlMnOp is invalid', 'key <key> is invalid'),
      ('a file named after its hash keeps the extension', '"0123456789abcdef0123456789abcdef.tmp" is not there', '"<key>.tmp" is not there'),
      ('Bearer', 'Authorization: Bearer abc.def', 'Authorization: <key>'),
      ('in JSON', '{"api_key": "abcdefghij"}', '{"api_key": "<key>"}'),
      ('a long string', 'id 9f8e7d6c5b4a39281706f5e4d3c2b1a0 ok', 'id <key> ok'),
      ('a long string after a prefix', 'xai-Ab1Cd2Ef3Gh4Ij5Kl6Mn7Op8Qr9 ok', 'xai-<key> ok'),
      ('device id', '{3f2504e0-4f89-41d3-9a0c-0305e82c3301}', '{<key>}'),
    ]) {
      test(what, () => expect(redact(input, secrets: [key]), expected));
    }
  });

  group('addresses', () {
    test("the user's own AI service: also removed where a failed connection gives only the host name", () {
      const mine = ['https://ai.bob-home.net:8443/v1'];
      expect(redact('uri=https://ai.bob-home.net:8443/v1/chat', addresses: mine), 'uri=<address>/chat');
      expect(redact("Failed host lookup: 'ai.bob-home.net'", addresses: mine), "Failed host lookup: '<address>'");
      expect(redact('address = ai.bob-home.net:8443', addresses: mine), 'address = <address>');
    });
    test('query parameters and the account in a web address are removed, the address stays', () {
      expect(redact('GET https://api.github.com/repos/a/b/commits?path=data/db&per_page=1'), 'GET https://api.github.com/repos/a/b/commits?…');
      expect(redact('http://bob:pw@example.com/x'), 'http://example.com/x');
    });
  });

  group('camera and people', () {
    for (final (what, input, expected) in [
      ('serial number', 'Serial Number: 3012345, ok', 'Serial Number: <removed>, ok'),
      ('serial number, camel case', '{"bodySerialNumber":"3012345"}', '{"bodySerialNumber":<removed>}'),
      ('serial number, without a colon', 'camera serial number 3012345', 'camera serial number <removed>'),
      ('serial number, Chinese', '机身号：3012345', '机身号：<removed>'),
      ('owner name', 'Owner Name: Bob Smith\nnext', 'Owner Name: <removed>\nnext'),
      ('artist', 'artist=Bob Smith; iso=100', 'artist=<removed>; iso=100'),
      ('GPS', 'GPSLatitude: 39.9042 N, iso 100', 'GPSLatitude: <removed>iso 100'),
      ('GPS, Chinese', '坐标：[39.9, 116.4]', '坐标：<removed>]'),
      ('mail address', 'mail bob.s@example.com now', 'mail <removed> now'),
    ]) {
      test(what, () => expect(redact(input), expected));
    }
  });

  test("set up for this device: knows the stored key of every provider and the user's own addresses, and keeps the built-in ones", () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({
      'ai_key_anthropic': 'first key',
      'ai_key_custom': 'second key',
      'ai_endpoint_custom': 'http://10.0.0.5:1234/v1',
      'ai_endpoint_openai': 'https://api.openai.com/v1/chat/completions',
      'ai_max_edge': 1568,
    });
    final r = await LogRedactor.forThisDevice();
    expect(r.apply('first key, second key'), '<key>, <key>');
    expect(r.apply('http://10.0.0.5:1234/v1/x, 10.0.0.5'), '<address>/x, <address>');
    expect(r.apply('https://api.openai.com/v1/chat/completions'), 'https://api.openai.com/v1/chat/completions');
  });

  test('system user name and computer name: replaced only as whole words, and not when too generic', () {
    const names = ['bob', 'BOB-PC', '小明', 'user', 'x'];
    expect(redact('host Bob-PC, login bob; bobcat stays', names: names), 'host <user>, login <user>; bobcat stays');
    expect(redact('我是小明的电脑', names: names), '我是<user>的电脑');
    expect(redact('user x pressed', names: names), 'user x pressed');
  });

  // Every debugPrint of the app as it is written now, with difficult paths and names.
  group('every kind of line in the app: no name is left, and what matters is still there', () {
    const win = r"C:\Users\Bob Smith\Bob's 照片\Bob (1).ARW", phone = '/storage/emulated/0/Bob Smith/Bob (1).ARW';
    String os(String path) => "PathNotFoundException: Cannot open file, path = '$path' (OS Error: not found, errno = 2)";
    for (final path in [win, phone]) {
      final last = path.split('/').last, name = logName(path);
      final lines = {
        '[RawBridge] full: 812ms ($last)': 'full: 812ms',
        '[Photo] open $name, decoded before': 'decoded before',
        '[Photo] $name is shown after 1402 ms, 812 MB used, 3105 MB free': 'is shown after 1402 ms, 812 MB used',
        '[Photo] cannot open $name: RawDecodeException(-100009): Input/output error': '(-100009): Input/output error',
        '[Photo] cannot open $name: ${os(path)}': 'errno = 2',
        '[RawBridge] decoded $name, ppg, 1222 ms: Nikon Z 6_2, nikon_load_raw(), 14 bit, Bayer, 6064x4040, software Ver.01.00, '
                'black 1008, white 15520, brightest 15520, damaged data (3)':
            'ppg, 1222 ms: Nikon Z 6_2, nikon_load_raw(), 14 bit, Bayer, 6064x4040, software Ver.01.00, '
            'black 1008, white 15520, brightest 15520, damaged data (3)',
        '[RawBridge] decoded $name, ahd, 900 ms: Google Pixel 8, DNG 1.4, lossless_dng_load_raw(), 12 bit, no mosaic, '
                '4096x3072, software Adobe DNG Converter 15.4 (Windows), no white balance, no color matrix':
            'Google Pixel 8, DNG 1.4, lossless_dng_load_raw(), 12 bit, no mosaic, 4096x3072, '
            'software Adobe DNG Converter 15.4 (Windows), no white balance, no color matrix',
        '[RawBridge] cannot decode $name, ppg, 3 ms: Unsupported file format or not RAW file (-2), 800 B, '
                'starts with 3C 21 44 4F 43 54 59 50 45 20 68 74':
            'not RAW file (-2), 800 B, starts with 3C 21 44 4F 43 54 59 50 45 20 68 74',
        '[ImageLoader] decoded $name, 180 ms: Canon EOS R5, 6000x4000, EXIF orientation 6, RGB color profile "Display P3", converted':
            'Canon EOS R5, 6000x4000, EXIF orientation 6, RGB color profile "Display P3", converted',
        '[ImageLoader] cannot decode $name, 3 ms: FormatException: Invalid image data (65500 × 65500, 650 B), 650 B, starts with FF D8':
            'Invalid image data (65500 × 65500, 650 B), 650 B, starts with FF D8',
        '[Presets] cannot read ${logName('Bob (1).xmp')}, 11 B, starts with 3C 78: XmlParserException: bad': 'starts with 3C 78',
        '[Presets] ${logName('Bob (1).xmp')} has 1 settings, without its white balance': 'without its white balance',
        "[Import] cannot list the folder: FileSystemException: Directory listing failed, path = '${path.replaceAll('.ARW', '')}' "
                '(OS Error: Permission denied, errno = 13)':
            'errno = 13',
        '[Import] thumbnails read, 812 ms, 3 failed: $name RawDecodeException(-2): Unsupported file format, $name x':
            'RawDecodeException(-2): Unsupported file format',
        '[Sidecar] $name: selection data is missing (cannot read assets [a1.png]), references are kept': 'selection data is missing',
        '[Sidecar] cannot read the edits of $name (corrupt): FormatException: Unexpected end; the file will not be overwritten':
            'Unexpected end',
        '[Sidecar] cannot read the edits of $name (ioError): ${os('$path.lightkiln.json')}; the file will not be overwritten':
            'errno = 2',
        '[Sidecar] cannot save $name: changedOnDisk': 'changedOnDisk',
        '[Sidecar] cannot save $name: saved edits are unreadable (corrupt)': 'saved edits are unreadable (corrupt)',
        '[Sidecar] cannot save $name: ${os('$path.lightkiln.json')}': 'errno = 2',
        '[Sidecar] skipped saving $name: read-only': 'read-only',
        '[Sidecar] the original file of $name is unreadable and was renamed to *.corrupt-20260304T050607Z':
            'renamed to *.corrupt-20260304T050607Z',
        '[Sidecar] discarded the unreadable file of $name, renamed to *.corrupt-20260304T050607Z': 'renamed to *.corrupt-',
        '[Sidecar] cannot clean up the assets of $name: ${os(path)}': 'errno = 2',
        '[Sidecar] $name: unknown entries kept verbatim [locals.0.new]': 'locals.0.new',
        '[Sidecar] $name: recorded source 6000x4000 does not match 7008x4672, read-only': '7008x4672',
        '[Sidecar] $name: edits read from a file of version 3.0.0+98, exposure 0.50, crop':
            'edits read from a file of version 3.0.0+98, exposure 0.50, crop',
        '[Sidecar] saved $name 14 times: exposure 0.50, curves': '14 times: exposure 0.50, curves',
        '[Sidecar] failed to save 2 photos: $name, $name': 'failed to save 2 photos',
        '[HDR] merge started: $name, $name x, 812 MB used': 'merge started: ',
        '[HDR] merge done in 3.1 s (check 5 ms, decode 1000 ms, merge 2000 ms, save 80 ms), $name, 6000x4000':
            'done in 3.1 s (check 5 ms, decode 1000 ms, merge 2000 ms, save 80 ms)',
        '[HDR] merge failed in decode, 15% after 1.0 s (decode 1000 ms), 812 MB used: HDR merge: failed to decode $path: boom':
            'failed in decode, 15% after 1.0 s (decode 1000 ms), 812 MB used: HDR merge: failed to decode',
        '[RawMerge] $name: Nikon Z 6_2, mosaic, 6064x4040, 0.0333 s, ISO 100, f/5.6':
            'Nikon Z 6_2, mosaic, 6064x4040, 0.0333 s, ISO 100, f/5.6',
        '[SourceProbe] $path: ${os(path)}': 'errno = 2',
        '[App] open: $name, 6064x4040, edits: exposure 0.50, curves; 3 photos in the list':
            '6064x4040, edits: exposure 0.50, curves; 3 photos in the list',
        '[AI] rendering $name for a request': 'for a request',
        '[AI] skip $name: only its RAW file gets a suggestion': 'only its RAW file gets a suggestion',
        '[AI] give up $name: not decoded after 8 s': 'not decoded after 8 s',
        '[Export] $name started: jpeg 95, watermark, exposure 0.50, lutNameA, curves, 812 MB used, 3105 MB free':
            'started: jpeg 95, watermark, exposure 0.50, lutNameA, curves, 812 MB used, 3105 MB free',
        '[Export] $name still in super-resolution after 30.0 s, 12%, 812 MB used': 'in super-resolution after 30.0 s, 12%, 812 MB used',
        '[Export] $name done in 1.6 s (decode 1200 ms, render 340 ms, encode 40 ms, write 20 ms), 6000x4000, 8.1 MB':
            'done in 1.6 s (decode 1200 ms, render 340 ms, encode 40 ms, write 20 ms), 6000x4000, 8.1 MB',
        '[Export] $name failed in write after 1.5 s (decode 1000 ms, write 5 ms), 812 MB used: ${os(path)}': 'failed in write after 1.5 s',
        '[LutLibrary] Import failed for $path: ${os(path)}': 'errno = 2',
        '[LutTextureCache] Failed to load LUT "Bob (1).vlt": FormatException: LUT_3D_SIZE': 'LUT_3D_SIZE',
        '[Thumbnail] ${logName('Bob (1).cube')} failed: Bad state: lost device': 'failed: Bad state: lost device',
        '[LutLibrary] Deleted: "Bob (1).cube"': 'Deleted',
        '[LutLibrary] Imported: "Bob (1).cube" -> "Bob (1)_1.cube"': 'Imported',
        '[ImageUtil] loadWatermarkFileImage "$path" failed: ${os(path)}': 'errno = 2',
        '[WatermarkAsset] readImageBytes "Bob (1).png" failed: ${os(path)}': 'errno = 2',
        '[Tether] new photo $name, cannot read its thumbnail: ${os(path)}': 'errno = 2',
        '[Tether] left out $name (non-ASCII path): its RAW file is listed': 'its RAW file is listed',
        '[Camera] received $name (on the network), 36.9 MB': 'on the network), 36.9 MB',
        '[Camera] cannot save $name': 'cannot save',
        '[Camera] cannot move a photo to the folder: Rename failed, path = $path, OS Error: Access is denied, errno = 5':
            'errno = 5',
        '[Update] failed to install 3.0.1, log of the setup program:\n'
                '2026-03-04 05:06:07.089   Setup command line: /VERYSILENT /DIR=${path.replaceAll('.ARW', '')} /LANG=zh\n'
                '2026-03-04 05:06:07.089   Dest filename: $path\n'
                '2026-03-04 05:06:07.089   The existing file appears to be in use (32). Retrying.':
            'The existing file appears to be in use (32). Retrying.',
        '[Update] download failed in receive, 1.6 MB received after 9.1 s, 312 MB used: '
                'UpdateException(download, FileSystemException: writeFrom failed, path = $path (OS Error: full, errno = 28))':
            'errno = 28',
        '[LensfunDB] Skipped $path: XmlParserException: bad': 'bad',
        '[RawMerge] Could not clear leftover files: ${os(path)}': 'errno = 2',
        '[Uncaught] ${os(path)}\n#0      _Load.run (package:lightkiln/services/load.dart:12:3)': 'package:lightkiln/services/load.dart:12:3',
        '[FlutterError] Exception: Invalid image data (resolving an image codec)\nPath: $path\n#0      _futurize (dart:ui/painting.dart:9223)':
            'Invalid image data (resolving an image codec)',
      };
      lines.forEach((line, kept) {
        test('${path == win ? 'Windows' : 'Android'} ${line.substring(0, line.indexOf(']') + 1)} $kept', () {
          final out = redact(line);
          expect(out, isNot(matches(RegExp('bob|smith|照片|storage|users', caseSensitive: false))));
          expect(out, contains(kept));
          expect(out, contains(RegExp(r'<(file|path) 1')));
          expect(out.substring(0, out.indexOf(']') + 1), line.substring(0, line.indexOf(']') + 1));
        });
      });
    }
  });

  test('with nothing to remove not a character changes', () {
    for (final line in [
      '[AI] request started: anthropic, claude-haiku-4-5-20251001, photo of 0.2 MB, 812 MB used, 3105 MB free',
      '[AI] request failed in answer, HTTP 429, application/json; charset=utf-8, 312 B, stop_reason: null after 0.4 s '
          '(answer 412 ms): Number of requests has exceeded your rate limit',
      '[AI] asking again without output_config: This model does not support the effort parameter.',
      '[AI] models of custom_openai: HTTP 200, 28 models',
      '[Clipboard] cannot copy: PlatformException(Clipboard error, Unable to open clipboard, 5, null)',
      '[SrService] upscaleFull: 6000x4000 → 12000x8000',
      '[SrService:isolate] 12/96 (13%)',
      '[Warmup] develop (3/12)',
      '[RawMerge] 2 -> reference: [1.0002, 0.0001, -3.25]',
      "[ShaderRegistry] assets/shaders/core/scale_level.frag failed to load: Exception: Asset not found",
      '[RawMerge] Reference 2, exposures [1.0, 4.0], 0 not aligned',
      '#12     RawUnsupportedCompressionException.throwIfUnsupported (package:lightkiln/native/raw_bridge.dart:120:5)',
      '[SrService] Session ready. inputs=[input]',
      "[HDR] type 'Null' is not a subtype of type 'String' in type cast",
      '[Export] batch ended: 11 done, 1 failed, 0 cancelled',
      '[Export] stopped because the user left the app, starting again: Exception: rasterization failed',
      '[Log] left out 620 repeats of: [Preview] failed: lost device',
      '[App] app: 3.0.0 (98), os: Android 14 (API 34, arm64-v8a), model: Google Pixel 8, '
          'firmware: shiba AP2A.240805.005 release-keys, renderer: Impeller, memory: 12 GB, cpus: 8, locale: zh_CN, '
          'dart: 3.12.1 (stable) (Tue May 26 01:02:21 2026 -0700) on "android_arm64", 812 MB used, 3105 MB free',
      '[App] app: 3.0.0 (98), os: Ubuntu 24.04.1 LTS (ubuntu:GNOME wayland), gpu: amdgpu 1002:744C, renderer: Skia',
      '[App] settings: ai_max_edge=1568, export_format=tiff, export_jpeg_quality=92, locale=zh_CN, pressure_gamma=1.5',
      '[App] the last run did not close: it crashed, was killed, or is still open',
      '[App] in the background, 812 MB used, 3105 MB free',
      '[Window] 1080x2340 at 2.75, portrait, system bars: top 90, bottom 60',
      '[Window] the app draws the title bar',
      '[Permission] cannot read photos: access to all files was refused',
      '[Import] 120 files: 100 new, 5 listed already, 15 left out by rawPriority',
      '[Import] 8123 photos in 41 albums, 132 ms, left out: 310 rawTwin, 12 unsupported',
      '[Import] folder (non-ASCII path): 120 photos, left out: 15 notRaw',
      '[Import] pictures: 96 from the system, 12 made from the photos',
      '[Segmentation] failed in load after 0.4 s (load 412 ms), 812 MB used, 3105 MB free: the model is not available',
      '[SmartRegion] done in 0.1 s (render 40 ms, select 35 ms), 1280x853',
      '[GpuLimits] largest texture: 16384',
      '[Frames] 32 frames took more than 100 ms within 30.0 s, the longest 372 ms: '
          'wait 2 ms, build 30 ms, queue 300 ms, raster 40 ms',
      '[ViewportRender] the picture was finished 5.3 s after the last change, edits: denoiseLuma 40.00',
      '[Histogram] the whole picture is black, edits: exposure -10.00, lutNameA, curves',
      '[LutTextureCache] a LUT that the edits use is not installed',
      '[LensfunDB] NIKKOR Z 24-70mm f/4 S at 35.0 mm, f/4.0 on NIKON CORPORATION NIKON Z 6_2: '
          'found "Nikkor Z 24-70mm f/4 S", distortion, lateral CA, vignetting',
      '[LensfunDB] smc PENTAX-DA 18-135mm F3.5-5.6 ED AL [IF] DC WR / RICOH at 18.0 mm, f/0.0 on PENTAX K-3: '
          'no profile of the lens for this camera',
      '[Pen] first stroke: 84 points in 1200 ms, pressure 0.02 to 0.64, the pen reports 0.0 to 1024.0',
      '[ViewportRender] base failed, keeping last frame: '
          'TextureTooLarge: 20000×13000, the maximum texture size of this device is 16384\n'
          'edits: exposure 0.50, 2 local adjustments with 14 strokes\n'
          '#0      GpuLimits.check (package:lightkiln/render/gpu_limits.dart:65:29)',
      '[Camera] search: found usb:04da,2382\nnot supported: 05ac:12a8',
      '[Camera] lightkiln_camera: Model DC-S5, firmware 2.9, used as Panasonic DC-S5',
      '[Camera] lightkiln_camera: camera: refused command 9404 (3000011 0 0): PTP General Error 2002',
      '[Camera] lightkiln_camera: gp_camera_trigger_capture [gphoto2-camera.c:1365]: '
          "'camera->functions->trigger_capture (camera, context)' failed: -1",
      '[Camera] cannot connect: E_CAMERA, Could not claim the USB device (-53)',
      '[Tether] watching a folder with 120 photos (on the network)',
      '[Update] 3.0.1 is available: lightkiln_v3.0.1_Windows_Setup.exe, 45.2 MB, downloaded already',
      '[Update] download done in 12.3 s (connect 140 ms, receive from 1.6 MB 11980 ms, verify 160 ms)',
      '[Update] failed to install 3.0.1, log of the setup program:\n*** Setup exit code: 5',
      '[Exit] native crash, status 11, in the background, 812 MB used: crash\n'
          'signal 11 (SIGSEGV), SEGV_MAPERR at 0xb400007000000010\n'
          'thread DartWorker\n'
          '#0 liblightkiln_raw.so 0x1b1ac0 lightkiln_raw_decode+24\n'
          '#1 liblightkiln_raw.so 0x2c4 _ZN6LibRaw23lossless_jpeg_load_rawEv+1024\n'
          '#2 vulkan.adreno.so 0x7f0',
      '[Exit] not responding, on the screen: Input dispatching timed out\n'
          '"main" prio=5 tid=1 Native\n'
          'native: #00 pc 00000000000a1b2c  libc.so (syscall+28)\n'
          'at com.lightkiln.lightkiln.MainActivity.onCreate(MainActivity.kt:12)',
      '[Exit] not responding, on the screen: user request after error: Input dispatching timed out '
          '(3f2a1b0 com.lightkiln.lightkiln/com.lightkiln.lightkiln.MainActivity is not responding. Waited 5001ms)',
      '[Exit] user stopped, status 21, in the background: stop com.lightkiln.lightkiln.debug due to from pid 25441',
      '[Exit] closed by the user: "com.lightkiln.lightkiln"',
      '[Exit] crash: exception c0000005 in flutter_windows.dll 0.0.0.0 at 0x00000000001b1ac0, lightkiln.exe 3.0.0.98',
      '[Logcat] E/AndroidRuntime: FATAL EXCEPTION: main\nProcess: com.lightkiln.lightkiln, PID: 4000\n'
          'java.lang.IllegalStateException: Already closed\n'
          '\tat com.lightkiln.lightkiln.LightkilnCameraPlugin.stop(LightkilnCameraPlugin.kt:212)',
      '[Logcat] E/flutter: [ERROR:flutter/impeller/base/validation.cc(53)] Break on ImpellerValidationBreak to inspect: '
          'Could not create image',
    ]) {
      expect(redact(line), line);
    }
  });

  test('a very long line and many lines do not hang', () {
    final long = r'C:\Users\Bob\' * 3000 + 'a' * 100000 + ' /x/y/' * 5000;
    final many = [for (var i = 0; i < 1000; i++) '[Sidecar] cannot write C:\\Users\\Bob\\DSC$i.ARW: Access denied'].join('\n');
    final watch = Stopwatch()..start();
    expect(redact(long), isNot(contains('Bob')));
    expect(redact(many), isNot(contains('Bob')));
    expect(watch.elapsedMilliseconds, lessThan(5000));
  });
}
