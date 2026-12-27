// The log that goes out with feedback: user names, paths, file names, keys, addresses, serial
// numbers, owner names, GPS and mail addresses are removed, and everything else is unchanged.
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:e4pix/services/feedback/log_redactor.dart';

void main() {
  String redact(String s, {List<String> secrets = const [], List<String> addresses = const [], List<String> names = const []}) =>
      LogRedactor(secrets: secrets, addresses: addresses, names: names).apply(s);

  group('路径', () {
    for (final (what, input, expected) in [
      ('Windows', r'[HDR] Saved C:\Users\Bob\Pictures\DSC01234.jpg', '[HDR] Saved <file 1>.jpg'),
      ('Windows，正斜杠', 'C:/Users/Bob/DSC01234.ARW: bad', '<file 1>.arw: bad'),
      ('Windows，转义过的', r'path = C:\\Users\\Bob\\a.ARW', 'path = <file 1>.arw'),
      ('有空格、括号、点', r'x (C:\Users\Bob Smith\My.Trip 2024\DSC (1).final.ARW)', 'x (<file 1>.arw)'),
      ('有中文', r'[Sidecar] D:\照片\小明 婚礼\图 1.ARW：坏了', '[Sidecar] <file 1, non-ASCII>.arw：坏了'),
      ('有撇号', r"open 'C:\Users\Bob\Bob's photo.CR3' (OS Error: 2)", "open '<file 1>.cr3' (OS Error: 2)"),
      ('网络位置', r'\\nas\bob\2024\a.NEF is gone', '<file 1>.nef is gone'),
      ('长路径前缀', r'\\?\C:\Users\Bob\a.NEF is gone', '<file 1>.nef is gone'),
      ('安卓', '[Sidecar] 跳过写入 /storage/emulated/0/DCIM/Bob/IMG_1.dng：只读', '[Sidecar] 跳过写入 <file 1>.dng：只读'),
      ('安卓，前面没有空格', 'path:/storage/emulated/0/DCIM/IMG_1.dng', 'path:<file 1>.dng'),
      ('安卓应用自己的', '/data/user/0/com.yusuaois.e4pix/files/luts/bob.cube', '<file 1>.cube'),
      ('Linux', '/home/bob/a b/c.raf not found', '<file 1>.raf not found'),
      ('macOS 外接盘', '/Volumes/Bob SSD/c.raf not found', '<file 1>.raf not found'),
      ('content://', 'open content://media/external/images/media/1000012345 failed', 'open <path 1> failed'),
      ('file://', 'file:///home/bob/a.jpg failed', '<file 1>.jpg failed'),
      ('file://，Windows', 'file:///C:/Users/Bob/a.jpg failed', '<file 1>.jpg failed'),
      ('文件夹，到行尾', '[Tether] Starting session: C:\\Users\\Bob Smith\\Tether shots\nnext', '[Tether] Starting session: <path 1>\nnext'),
      ('文件夹名带点，不当成扩展名', '/home/bob/Bob.Smith', '<path 1>'),
      ('文件夹在引号里', r"path = 'C:\Users\Bob\x' (OS Error: 5)", "path = '<path 1>' (OS Error: 5)"),
      ('一行两个', r'moved C:\Users\Bob\in to D:\Bob\out', 'moved <path 1><path 2>'),
      ('一行两个，安卓', '/storage/a/x.ARW 的原文件读不出，已改名为 /storage/a/x.ARW.e4pix.json.bak',
        '<file 1>.arw 的原文件读不出，已改名为 <file 1>.arw.e4pix.json.bak'),
    ]) {
      test(what, () => expect(redact(input), expected));
    }

    test('同一张照片每次都是同一个号，RAW、JPG 和编辑文件也是', () {
      final r = LogRedactor();
      expect(r.apply(r'C:\a\DSC1.ARW'), '<file 1>.arw');
      expect(r.apply(r'C:\a\DSC2.ARW'), '<file 2>.arw');
      expect(r.apply('(DSC1.ARW)'), '(<file 1>.arw)');
      expect(r.apply(r'C:\a\DSC1.JPG'), '<file 1>.jpg');
      expect(r.apply(r'C:\a\DSC2.ARW.e4pix.json'), '<file 2>.arw.e4pix.json');
    });
  });

  group('不带路径的文件名', () {
    for (final (what, input, expected) in [
      ('照片', 'cannot decode 小明.ARW today', 'cannot decode <file 1, non-ASCII>.arw today'),
      ('括号里，有空格和括号', '[RawBridge] full: 812ms (My photo (2).ARW)', '[RawBridge] full: 812ms (<file 1>.arw)'),
      ('引号里', 'readImageBytes "Bob logo.png" failed', 'readImageBytes "<file 1>.png" failed'),
      ('资源里的图不算', 'assets/borders/logos/light/canon.png', 'assets/borders/logos/light/canon.png'),
    ]) {
      test(what, () => expect(redact(input), expected));
    }
  });

  group('密钥', () {
    const key = 'my-very-own.key';
    for (final (what, input, expected) in [
      ('存着的，原样', 'bad key $key!', 'bad key <key>!'),
      ('OpenAI 一类', 'Incorrect API key provided: sk-proj-ab12****wxyz. You can', 'Incorrect API key provided: <key> You can'),
      ('Google', 'key AIzaSyA1234567890abcdef is invalid', 'key <key> is invalid'),
      ('Bearer', 'Authorization: Bearer abc.def', 'Authorization: <key>'),
      ('JSON 里的', '{"api_key": "abcdefghij"}', '{"api_key": "<key>"}'),
      ('一长串', 'id 9f8e7d6c5b4a39281706f5e4d3c2b1a0 ok', 'id <key> ok'),
      ('接在前缀后面的一长串', 'xai-Ab1Cd2Ef3Gh4Ij5Kl6Mn7Op8Qr9 ok', 'xai-<key> ok'),
      ('设备编号', '{3f2504e0-4f89-41d3-9a0c-0305e82c3301}', '{<key>}'),
    ]) {
      test(what, () => expect(redact(input, secrets: [key]), expected));
    }
  });

  group('地址', () {
    test('自己填的 AI 服务：连不上时只有主机名的也去掉', () {
      const mine = ['https://ai.bob-home.net:8443/v1'];
      expect(redact('uri=https://ai.bob-home.net:8443/v1/chat', addresses: mine), 'uri=<address>/chat');
      expect(redact("Failed host lookup: 'ai.bob-home.net'", addresses: mine), "Failed host lookup: '<address>'");
      expect(redact('address = ai.bob-home.net:8443', addresses: mine), 'address = <address>');
    });
    test('网址的参数、里面的账号去掉，网址留着', () {
      expect(redact('GET https://api.github.com/repos/a/b/commits?path=data/db&per_page=1'), 'GET https://api.github.com/repos/a/b/commits?…');
      expect(redact('http://bob:pw@example.com/x'), 'http://example.com/x');
    });
  });

  group('相机和人', () {
    for (final (what, input, expected) in [
      ('序列号', 'Serial Number: 3012345, ok', 'Serial Number: <removed>, ok'),
      ('序列号，驼峰', '{"bodySerialNumber":"3012345"}', '{"bodySerialNumber":<removed>}'),
      ('序列号，没有冒号', 'camera serial number 3012345', 'camera serial number <removed>'),
      ('序列号，中文', '机身号：3012345', '机身号：<removed>'),
      ('机主名', 'Owner Name: Bob Smith\nnext', 'Owner Name: <removed>\nnext'),
      ('作者', 'artist=Bob Smith; iso=100', 'artist=<removed>; iso=100'),
      ('GPS', 'GPSLatitude: 39.9042 N, iso 100', 'GPSLatitude: <removed>iso 100'),
      ('GPS，中文', '坐标：[39.9, 116.4]', '坐标：<removed>]'),
      ('邮箱', 'mail bob.s@example.com now', 'mail <removed> now'),
    ]) {
      test(what, () => expect(redact(input), expected));
    }
  });

  test('照这台设备配好的：每一家存着的密钥、自己填的地址都认得，自带的地址留着', () async {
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

  test('系统用户名、电脑名：整个词才换；太普通的不换', () {
    const names = ['bob', 'BOB-PC', '小明', 'user', 'x'];
    expect(redact('host Bob-PC, login bob; bobcat stays', names: names), 'host <user>, login <user>; bobcat stays');
    expect(redact('我是小明的电脑', names: names), '我是<user>的电脑');
    expect(redact('user x pressed', names: names), 'user x pressed');
  });

  // Every debugPrint of the app as it is written now, with difficult paths and names.
  group('应用里的每一种写法：不留下名字，该看的还在', () {
    const win = r"C:\Users\Bob Smith\Bob's 照片\Bob (1).ARW", phone = '/storage/emulated/0/Bob Smith/Bob (1).ARW';
    String os(String path) => "PathNotFoundException: Cannot open file, path = '$path' (OS Error: 找不到, errno = 2)";
    for (final path in [win, phone]) {
      final last = path.split('/').last;
      final lines = {
        '[RawBridge] rgba8 ahd: 812ms cancelled ($last)': 'rgba8 ahd: 812ms cancelled',
        '[RawBridge] full: 812ms ($last)': 'full: 812ms',
        '[Sidecar] $path: 选区数据缺失（资产 [a1.png] 读不出），引用原样保留': '选区数据缺失',
        '[Sidecar] 读取失败 $path（corrupt）：FormatException: Unexpected end；原文件不会被覆盖': 'Unexpected end',
        '[Sidecar] 读取失败 $path（ioError）：${os('$path.e4pix.json')}；原文件不会被覆盖': 'errno = 2',
        '[Sidecar] 不写入 $path：newer': 'newer',
        '[Sidecar] 写入失败 $path：${os('$path.e4pix.json')}': 'errno = 2',
        '[Sidecar] 跳过写入 $path：只读': '只读',
        '[Sidecar] $path 的原文件读不出，已改名为 $path.e4pix.json.corrupt-2026': '已改名为',
        '[Sidecar] 放弃读不懂的 $path，原文件已改名为 $path.e4pix.json.bak': '已改名为',
        '[Sidecar] 清理资产失败 $path：${os(path)}': 'errno = 2',
        '[Sidecar] $path：读不懂的项原样保留 [locals.0.new]': 'locals.0.new',
        '[Sidecar] $path：记录的源图 6000x4000 与 7008x4672 不符，只读': '7008x4672',
        '[Sidecar] 不写入 $path：SidecarLoadFailed': 'SidecarLoadFailed',
        '[HDR] Saved $path': 'Saved',
        '[RawMerge] Saved $path': 'Saved',
        '[SourceProbe] $path：${os(path)}': 'errno = 2',
        '[AI] skip JPG in rawPriority mode: $path': 'rawPriority',
        '[ExportQueue] Job failed: $path: Exception: boom': 'boom',
        '[LutLibrary] Import failed for $path: ${os(path)}': 'errno = 2',
        '[LutTextureCache] Failed to load LUT "Bob (1).vlt": FormatException: LUT_3D_SIZE': 'LUT_3D_SIZE',
        '[LutLibrary] Deleted: "Bob (1).cube"': 'Deleted',
        '[LutLibrary] Imported: "Bob (1).cube" -> "Bob (1)_1.cube"': 'Imported',
        '[ImageUtil] loadWatermarkFileImage "$path" failed: ${os(path)}': 'errno = 2',
        '[WatermarkAsset] readImageBytes "Bob (1).png" failed: ${os(path)}': 'errno = 2',
        '[Tether] Starting session: ${path.substring(0, path.length - 4)}': 'Starting session',
        '[Tether] Stopping session: ${path.substring(0, path.length - 4)}': 'Stopping session',
        '[LensfunDB] Skipped $path: XmlParserException: bad': 'bad',
        '[RawMerge] Could not clear leftover files: ${os(path)}': 'errno = 2',
        '[Uncaught] ${os(path)}\n#0      _Load.run (package:e4pix/services/load.dart:12:3)': 'package:e4pix/services/load.dart:12:3',
      };
      lines.forEach((line, kept) {
        test('${path == win ? 'Windows' : '安卓'} ${line.substring(0, line.indexOf(']') + 1)} $kept', () {
          final out = redact(line);
          expect(out, isNot(matches(RegExp('bob|smith|照片|storage|users', caseSensitive: false))));
          expect(out, contains(kept));
          expect(out, contains(RegExp(r'<(file|path) 1')));
          expect(out.substring(0, out.indexOf(']') + 1), line.substring(0, line.indexOf(']') + 1));
        });
      });
    }
  });

  test('没有要去掉的，一个字都不变', () {
    for (final line in [
      '[AI] Requesting suggestion: provider=Anthropic, model=claude-haiku-4-5-20251001, image=212KB',
      '[SrService] upscaleFull: 6000x4000 → 12000x8000',
      '[SrService:isolate] 12/96 (13%)',
      '[Warmup] develop (3/12)',
      '[RawMerge] 2 -> reference: [1.0002, 0.0001, -3.25]',
      "[ShaderRegistry] assets/shaders/core/scale_level.frag failed to load: Exception: Asset not found",
      '[RawMerge] Reference 2, exposures [1.0, 4.0], 0 not aligned',
      '#12     RawUnsupportedCompressionException.throwIfUnsupported (package:e4pix/native/raw_bridge.dart:120:5)',
      '[SrService] Session ready. inputs=[input]',
      "[ExportQueue] type 'Null' is not a subtype of type 'String' in type cast",
    ]) {
      expect(redact(line), line);
    }
  });

  test('很长的一行、很多行：不会卡住', () {
    final long = r'C:\Users\Bob\' * 3000 + 'a' * 100000 + ' /x/y/' * 5000;
    final many = [for (var i = 0; i < 1000; i++) '[Sidecar] 写入失败 C:\\Users\\Bob\\DSC$i.ARW：Access denied'].join('\n');
    final watch = Stopwatch()..start();
    expect(redact(long), isNot(contains('Bob')));
    expect(redact(many), isNot(contains('Bob')));
    expect(watch.elapsedMilliseconds, lessThan(5000));
  });
}
