import 'dart:async';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../../persistence/codec_v2/sidecar_v2_io.dart';
import '../../persistence/new_file.dart';

/// 联机下载用的收件夹：下载的进程（`gphoto2`、`e4pix_camera`）只往这里存，存好的由这里搬进保存的文件夹。
///
/// 让 `gphoto2` 直接存进保存的文件夹时，碰到同名的它会停下来问要不要盖掉，没有人答，这一张和后面的就都不再下载；替它答「不」，
/// 它当作存好了，不留照片的相机里那张就删掉了。收件夹开始时是空的，问不到；名字由 [NewFile] 占，不盖掉已有的。
///
/// 它先下载成 `tmpfile…`，再在同一个文件夹里改名：看到正式的名字就是传完了的。
class TetherInbox {
  TetherInbox({required this.path, required this.destination, this.onSaved, this.onError});

  /// 收件夹
  final String path;

  /// 照片最后要去的文件夹
  final String destination;

  /// 搬好了一张，给的是搬过去之后的路径
  final void Function(String path)? onSaved;

  /// 有搬不动的。留在收件夹里，下一遍再试；同样的原因只报一次
  final void Function(FileSystemException error)? onError;

  /// 不用点开头：应用被强行结束时，里面的照片（相机里可能已经没有了）要用户自己找得到
  static final _name = RegExp(r'^e4pix-in-\d+-\d+$');
  static const _partPrefix = 'tmpfile';

  Map<String, int> _sizes = const {};
  final _reported = <Object>{};
  Future<void>? _sweeping;

  /// 在 [destination] 下面建一个空的
  static Future<TetherInbox> open(
    String destination, {
    required DateTime now,
    void Function(String path)? onSaved,
    void Function(FileSystemException error)? onError,
  }) async {
    for (var time = now; ; time = time.add(const Duration(seconds: 1))) {
      final dir = Directory(p.join(destination, _nameAt(time)));
      if (await dir.exists()) continue;
      await dir.create();
      return TetherInbox(path: dir.path, destination: destination, onSaved: onSaved, onError: onError);
    }
  }

  static String _nameAt(DateTime t) {
    String pad(int v) => '$v'.padLeft(2, '0');
    return 'e4pix-in-${t.year}${pad(t.month)}${pad(t.day)}-${pad(t.hour)}${pad(t.minute)}${pad(t.second)}';
  }

  /// [path] 在 [root] 下面的某个收件夹里。监听 [root] 的不理它：搬出来之后还会看到一次
  static bool contains(String root, String path) {
    final parts = p.split(p.relative(path, from: root));
    return parts.length > 1 && _name.hasMatch(parts.first);
  }

  /// 看一遍，连着两遍大小一样的搬走。上一遍还没看完时，回上一遍的
  Future<void> sweep() => _sweeping ??= _sweep(finished: false).whenComplete(() => _sweeping = null);

  /// 下载的进程退出之后：剩下的都搬走，没传完的删掉（相机里那份还在），空了就把收件夹也删掉
  Future<void> close() async {
    await _sweeping;
    await _sweep(finished: true);
    await _cleanUp();
  }

  /// 以前留下的收件夹（应用被强行结束）：传完的都搬出来。
  /// 没传完的和空了的文件夹，一天没有动过才删：另一个开着的 e4pix 可能正在用
  Future<void> recoverOthers({required DateTime now}) async {
    await for (final dir in Directory(destination).list()) {
      if (dir is! Directory || !_name.hasMatch(p.basename(dir.path)) || p.equals(dir.path, path)) continue;
      // 搬走里面的文件会改掉它的修改时间，先读
      final idle = now.difference((await dir.stat()).modified);
      final other = TetherInbox(path: dir.path, destination: destination, onSaved: onSaved, onError: onError);
      await other._sweep(finished: true);
      if (idle > const Duration(days: 1)) await other._cleanUp();
    }
  }

  Future<void> _sweep({required bool finished}) async {
    final sizes = <String, int>{};
    var failed = false;
    for (final file in await _files()) {
      final name = p.basename(file.path);
      if (name.startsWith(_partPrefix)) continue;
      try {
        final size = sizes[name] = await file.length();
        if (finished || _sizes[name] == size) await _move(file, name);
      } on FileSystemException catch (e) {
        // 已经不在了：另一个 e4pix 搬走了
        if (!await file.exists()) continue;
        failed = true;
        if (_reported.add(e.osError?.errorCode ?? e.message)) onError?.call(e);
      }
    }
    _sizes = sizes;
    if (!failed) _reported.clear();
  }

  Future<List<File>> _files() async {
    try {
      return await Directory(path).list().where((e) => e is File).cast<File>().toList();
    } on FileSystemException {
      return const [];
    }
  }

  Future<void> _move(File file, String name) async {
    if (await _sameContent(file, File(p.join(destination, name)))) {
      await file.delete();
      return;
    }
    final extension = p.extension(name);
    final saved = await NewFile.create(
      dir: destination,
      base: p.basenameWithoutExtension(name),
      extension: extension.isEmpty ? '' : extension.substring(1),
      // 旁边留着同名的编辑文件也算占了，不然新照片一进来就带着别的照片的调整
      isTaken: (path) => File(SidecarV2Io.sidecarPath(path)).exists(),
      // 只有改名这一句：它抛错时占着的文件会被删掉，改名成功之后再抛，删掉的就是相机里可能已经没有的这一张
      write: (claimed) => file.rename(claimed.path),
    );
    onSaved?.call(saved.path);
  }

  static Future<bool> _sameContent(File a, File b) async {
    if (!await b.exists() || await a.length() != await b.length()) return false;
    const chunk = 1 << 20;
    final x = await a.open();
    try {
      final y = await b.open();
      try {
        while (true) {
          final p = await x.read(chunk);
          final q = await y.read(chunk);
          if (p.length != q.length) return false;
          if (p.isEmpty) return true;
          for (var i = 0; i < p.length; i++) {
            if (p[i] != q[i]) return false;
          }
        }
      } finally {
        await y.close();
      }
    } finally {
      await x.close();
    }
  }

  Future<void> _cleanUp() async {
    try {
      for (final file in await _files()) {
        if (p.basename(file.path).startsWith(_partPrefix)) await file.delete();
      }
      // 不带 recursive：里面还有没搬走的就删不掉，留着
      await Directory(path).delete();
    } on FileSystemException {
      // 留着，下次连到同一个文件夹时再收拾
    }
  }
}
