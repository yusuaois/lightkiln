import 'dart:io';

import 'package:path/path.dart' as p;

import '../../core/constants/lut_formats.dart';
import '../../core/constants/raw_formats.dart';
import '../ai/ai_settings.dart';

/// 把日志里能认出人的东西换成占位：完整路径、照片的文件名、系统用户名、密钥、网址的参数、序列号、机主名、GPS、邮箱。
/// 分不清一处到哪里结束时多去掉一点
class LogRedactor {
  /// [secrets]：存着的密钥，原样出现就换掉。[addresses]：用户自己填的服务地址。[names]：系统用户名、电脑名
  LogRedactor({
    Iterable<String> secrets = const [],
    Iterable<String> addresses = const [],
    Iterable<String> names = const [],
  }) : _known = [
         for (final s in _longestFirst(secrets, 6)) (RegExp(RegExp.escape(s)), '<key>'),
         for (final a in _longestFirst(addresses.expand(_withHost), 4))
           (RegExp(RegExp.escape(a), caseSensitive: false), '<address>'),
       ],
       _names = [
         for (final n in _longestFirst(names, 2))
           if (!_genericNames.contains(n.toLowerCase())) _wholeWord(n),
       ];

  final List<(RegExp, String)> _known;
  final List<RegExp> _names;

  /// 文件名（不带扩展名）→ 编号：同一张照片在每一行里都是同一个号
  final _numbers = <String, int>{};

  String apply(String text) {
    var s = text;
    for (final (pattern, placeholder) in _known) {
      s = s.replaceAll(pattern, placeholder);
    }
    s = s.replaceAllMapped(_url, (m) => '${m[1]}${m[2]}${m[3] == null ? '' : '?…'}');
    s = s.replaceAllMapped(_contentUri, (m) => _file(m[0]!));
    s = s.replaceAllMapped(_path, (m) => _file(m[0]!));
    s = s.replaceAllMapped(_wrappedName, (m) => _file(m[0]!));
    s = s.replaceAllMapped(_bareName, (m) => _file(m[0]!));
    s = s.replaceAll(_keyShapes, '<key>');
    s = s.replaceAllMapped(_labelled, (m) => '${m[1]}<removed>');
    s = s.replaceAllMapped(_gps, (m) => '${m[1]}<removed>');
    s = s.replaceAll(_email, '<removed>');
    for (final name in _names) {
      s = s.replaceAll(name, '<user>');
    }
    return s;
  }

  /// 路径、文件名 → `<file 1>.arw`；认不出扩展名的（多半是文件夹）→ `<path 1>`。
  /// 路径里有非英文字符时注明：有的系统、库打不开这种路径
  String _file(String path) {
    final parts = path.split(RegExp(r'[\\/]+')).where((e) => e.trim().isNotEmpty);
    final name = parts.isEmpty ? path : parts.last.trim();
    final pieces = name.split('.');
    var stem = pieces.length;
    while (stem > 1 && _extensions.contains(pieces[stem - 1].toLowerCase())) {
      stem--;
    }
    final extension = pieces.sublist(stem).map((e) => '.${e.toLowerCase()}').join();
    final number = _numbers.putIfAbsent(pieces.sublist(0, stem).join('.').toLowerCase(), () => _numbers.length + 1);
    final note = path.contains(RegExp(r'[^\x00-\x7F]')) ? ', non-ASCII' : '';
    return '<${extension.isEmpty ? 'path' : 'file'} $number$note>$extension';
  }

  /// 照这台设备配好的：存着的密钥和地址、系统用户名、电脑名
  static Future<LogRedactor> forThisDevice() async {
    final ai = await AISettings.secrets();
    final env = Platform.environment;
    final home = env['USERPROFILE'] ?? env['HOME'];
    return LogRedactor(
      secrets: ai.keys,
      addresses: ai.endpoints,
      names: [
        for (final name in ['USERNAME', 'USER', 'LOGNAME', 'COMPUTERNAME', 'HOSTNAME']) ?env[name],
        if (home != null) p.basename(home),
        Platform.localHostname,
      ],
    );
  }

  static Iterable<String> _longestFirst(Iterable<String> all, int minLength) => {
    for (final s in all)
      if (s.trim().length >= minLength) s.trim(),
  }.toList()..sort((a, b) => b.length.compareTo(a.length));

  /// 地址本身，和里面的主机名：连不上时系统的错误里只有主机名
  static Iterable<String> _withHost(String address) {
    final uri = Uri.tryParse(address.trim());
    return [
      address,
      if (uri != null && uri.host.isNotEmpty) ...[uri.authority, uri.host],
    ];
  }

  /// 前后不能连着别的字母；中文的名字前后本来就连着字，不管
  static RegExp _wholeWord(String name) {
    final escaped = RegExp.escape(name);
    final ascii = !name.contains(RegExp(r'[^\x00-\x7F]'));
    return RegExp(ascii ? '(?<![A-Za-z0-9])$escaped(?![A-Za-z0-9])' : escaped, caseSensitive: false);
  }

  static const _genericNames = {
    'user',
    'users',
    'admin',
    'administrator',
    'root',
    'android',
    'localhost',
    'home',
    'pc',
  };

  /// 应用打得开的照片和 LUT
  static final _opened = [
    for (final e in [...RawFormats.extensions, ...RawFormats.standardExtensions, ...LutFormats.extensions])
      e.substring(1),
  ];

  static final _extensions = {
    ..._opened,
    ...['heic', 'heif', 'avif', 'jxl', 'gif', 'mp4', 'mov'],
    ...['3dl', 'xmp', 'json', 'e4pix', 'xml', 'txt', 'log', 'zip', 'bak', 'tmp', 'db'],
    ...['dart', 'dll', 'so', 'exe', 'onnx', 'frag'],
  };
  static final _anyExtension = '(?:${_extensions.join('|')})(?![A-Za-z0-9])';

  /// 不带路径时也去掉的：照片、LUT、预设和编辑文件
  static final _userExtension =
      '(?:${_opened.join('|')}'
      '|heic|heif|avif|jxl|3dl|xmp|e4pix)(?:\\.[A-Za-z0-9]+)*(?![A-Za-z0-9])';

  /// 路径里的一个字。引号在后面跟着空白、括号、标点时是结束的那个引号；冒号后面跟着空白时是句子里的；
  /// 盘符是下一个路径的开头
  static const _char = r'''(?:(?![A-Za-z]:[\\/])(?:[^\\/:*?"<>|\r\n']|'(?![\s,;.)\]]|$)|:(?![\s\\/]|$)))''';

  /// 开头：盘符、网络位置，或者一个不接在字母后面的斜杠（`package:a/b.dart`、`1/3` 不是）
  static const _root =
      r'''(?:file:/{2,3}(?:[A-Za-z]:[\\/]+)?|(?:\\\\[?.]\\)?(?<![A-Za-z0-9])[A-Za-z]:[\\/]+|\\\\[^\\/\s]+[\\/]+|(?<![\w./\\<>])/(?=[^\s/\\]))''';

  /// 后面的文件夹：分隔符前面是空白的不算（`从 /a/b 到 /c/d` 是两个）
  static const _folders = '(?:$_char*(?<!\\s)[\\\\/]+)';

  /// 结束：最后一个认得的扩展名；没有就到句子里的标点、行尾为止。以斜杠开头的至少有两级
  static final _path = RegExp(
    '(?:(?=[^/]|/[^/\\s]+[/\\\\]|//)$_root)$_folders*(?:$_char*\\.$_anyExtension|$_char*)',
    caseSensitive: false,
    multiLine: true,
  );

  static final _contentUri = RegExp(r'''content://[^\s"'<>,;)]+''');

  /// 括号、引号里的整个文件名，中间可以有空格
  static final _wrappedName = RegExp(
    '''(?<=[("“'「])[^"“”<>|:*?\\r\\n\\\\/]*?\\.$_userExtension(?=[)"”'」])''',
    caseSensitive: false,
  );

  static final _bareName = RegExp(
    '''(?<![\\p{L}\\p{N}_./\\\\<>-])[^\\s"'“”‘’「」<>|:*?\\\\/,，：；;()（）=]+\\.$_userExtension''',
    caseSensitive: false,
    unicode: true,
  );

  static final _url = RegExp(r'''\b(https?://)(?:[^\s/@"'<>]+@)?([^\s"'<>?]+)(\?[^\s"'<>]*)?''', caseSensitive: false);

  static final _keyShapes = RegExp(
    [
      r'\b(?:sk|pk|rk)-[\w*.-]{6,}',
      r'\bAIza[\w-]{10,}',
      r'\bBearer\s+[^\s"]+',
      r'''(?<=(?:api[-_ ]?key|token|secret|password|authorization)["']?\s*[:=]\s*["']?)[^\s"',}<]{8,}''',
      // 字母和数字混着的一长串，中间没有横线；和 8-4-4-4-12 的编号
      r'(?<![\w/])(?=[A-Za-z_]*\d)(?=[\d_]*[A-Za-z])\w{24,}',
      r'\b[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\b',
    ].join('|'),
    caseSensitive: false,
  );

  static final _labelled = RegExp(
    r'''((?:serial(?:[\s_-]*(?:number|num|no\.?))?|序列号|机身号|owner(?:[\s_-]*name)?|artist|copyright|机主|作者|版权)["']?\s*(?:[:=：]|(?<=number|no\.?)\s)\s*)[^\r\n,;，；)}]+''',
    caseSensitive: false,
  );

  static final _gps = RegExp(
    r'''(\b(?:gps\w*|latitude|longitude|lat|lng|lon)\b["']?\s*[:=：]?\s*|(?:经度|纬度|坐标)\s*[:=：]?\s*)[\[("']*[-+]?\d[\d.°'"′″\sNSEW,/()+-]*''',
    caseSensitive: false,
  );

  static final _email = RegExp(r'\b[\w.+-]+@[\w-]+(?:\.[\w-]+)+');
}
