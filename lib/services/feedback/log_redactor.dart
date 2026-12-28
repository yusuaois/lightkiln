import 'dart:io';

import 'package:path/path.dart' as p;

import '../../core/constants/lut_formats.dart';
import '../../core/constants/raw_formats.dart';
import '../ai/ai_settings.dart';

/// Replaces personal data in logs by placeholders: full paths, names of photos, user names, keys,
/// URL parameters, serial numbers, owner names, GPS positions, email addresses.
///
/// When the end of an item is unclear, it removes a little more.
class LogRedactor {
  /// [secrets] are stored keys, [addresses] custom endpoints, [names] the user name and computer
  /// name.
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

  /// File name without extension → number, so a photo has the same number in every line.
  final _numbers = <String, int>{};

  /// The id of the app ends like an edit file, so it is hidden from the rules.
  static const _appId = 'com.lightkiln.lightkiln', _hidden = '\x01';

  String apply(String text) {
    var s = text.replaceAll(_appId, _hidden);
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
    return s.replaceAll(_hidden, _appId);
  }

  /// Replaces a path or file name by `<file 1>.arw`, or by `<path 1>` without a known extension
  /// (mostly folders).
  ///
  /// Paths with characters outside ASCII are marked as such: some systems and libraries cannot open
  /// them.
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

  /// A redactor for this device, with its stored keys and endpoints, user name and computer name.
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

  /// The address and its host name: system errors about failed connections contain only the host.
  static Iterable<String> _withHost(String address) {
    final uri = Uri.tryParse(address.trim());
    return [
      address,
      if (uri != null && uri.host.isNotEmpty) ...[uri.authority, uri.host],
    ];
  }

  /// Matches a name with no letters next to it. Chinese names are exempt, because text there has no
  /// spaces.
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

  /// Extensions of the photos and LUTs that the app opens.
  static final _opened = [
    for (final e in [...RawFormats.extensions, ...RawFormats.standardExtensions, ...LutFormats.extensions])
      e.substring(1),
  ];

  static final _extensions = {
    ..._opened,
    ...['heic', 'heif', 'avif', 'jxl', 'gif', 'mp4', 'mov'],
    ...['3dl', 'xmp', 'json', 'lightkiln', 'e4pix', 'xml', 'txt', 'log', 'zip', 'bak', 'tmp', 'db'],
    ...['dart', 'dll', 'so', 'exe', 'onnx', 'frag'],
  };
  static final _anyExtension = '(?:${_extensions.join('|')})(?![A-Za-z0-9])';

  /// Extensions removed even without a path: photos, LUTs, presets and edit files.
  static final _userExtension =
      '(?:${_opened.join('|')}'
      '|heic|heif|avif|jxl|3dl|xmp|lightkiln|e4pix)(?:\\.[A-Za-z0-9]+)*(?![A-Za-z0-9])';

  /// A character of a path.
  ///
  /// A quote followed by whitespace, a bracket or punctuation closes the path. A colon followed by
  /// whitespace belongs to the sentence. A drive letter starts the next path.
  static const _char = r'''(?:(?![A-Za-z]:[\\/])(?:[^\\/:*?"<>|\r\n']|'(?![\s,;.)\]]|$)|:(?![\s\\/]|$)))''';

  /// Start of a path: a drive, a network share, or a slash that does not follow a letter, which
  /// rules out `package:a/b.dart` and `1/3`.
  static const _root =
      r'''(?:file:/{2,3}(?:[A-Za-z]:[\\/]+)?|(?:\\\\[?.]\\)?(?<![A-Za-z0-9])[A-Za-z]:[\\/]+|\\\\[^\\/\s]+[\\/]+|(?<![\w./\\<>])/(?=[^\s/\\]))''';

  /// Folders after the start. A separator after whitespace does not count: `from /a/b to /c/d` has
  /// two paths.
  static const _folders = '(?:$_char*(?<!\\s)[\\\\/]+)';

  /// A path ends at the last known extension, or else at punctuation or the end of the line. One
  /// that starts with a slash needs two levels.
  static final _path = RegExp(
    '(?:(?=[^/]|/[^/\\s]+[/\\\\]|//)$_root)$_folders*(?:$_char*\\.$_anyExtension|$_char*)',
    caseSensitive: false,
    multiLine: true,
  );

  static final _contentUri = RegExp(r'''content://[^\s"'<>,;)]+''');

  /// A whole file name in brackets or quotes, which may contain spaces.
  static final _wrappedName = RegExp(
    '''(?<=[("“'「])[^"“”<>|:*?\\r\\n\\\\/]*?\\.$_userExtension(?=[)"”'」])''',
    caseSensitive: false,
  );

  /// A file name without quotes.
  static final _bareName = RegExp(
    '''(?<![\\p{L}\\p{N}_./\\\\<>-])[^\\s"'“”‘’「」<>|:*?\\\\/,，：；;()（）=]+\\.$_userExtension''',
    caseSensitive: false,
    unicode: true,
  );

  static final _url = RegExp(r'''\b(https?://)(?:[^\s/@"'<>]+@)?([^\s"'<>?]+)(\?[^\s"'<>]*)?''', caseSensitive: false);

  static final _keyShapes = RegExp(
    [
      r'\b(?:sk|pk|rk)-[\w*.-]{6,}',
      r'\b(?:AIza|AQ\.)[\w-]{10,}',
      // An id and a secret.
      r'\b[0-9a-f]{32}\.\w{10,}',
      r'\bBearer\s+[^\s"]+',
      r'''(?<=(?:api[-_ ]?key|token|secret|password|authorization)["']?\s*[:=]\s*["']?)[^\s"',}<]{8,}''',
      // Long strings that mix letters and digits, except C++ functions, and ids in the form 8-4-4-4-12.
      r'(?<![\w/])(?!_Z)(?=[A-Za-z_]*\d)(?=[\d_]*[A-Za-z])\w{24,}',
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
