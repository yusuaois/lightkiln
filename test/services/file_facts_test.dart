// What a log says about a file: its name without the folder, what is unusual about its path, and the start of one that
// does not open.
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'package:lightkiln/services/debug/file_facts.dart';

import '../helpers/temp_dir.dart';

void main() {
  test('the name is without the folder, with what can keep the file from opening', () {
    final home = p.join('Users', 'Bob', 'DSC (1).ARW');
    expect(logName(home), '"DSC (1).ARW"');
    expect(logName('//nas/bob/a.ARW'), '"a.ARW" (on the network)');
    expect(logName(p.join('照片', 'a.ARW')), '"a.ARW" (non-ASCII path)');
    final long = p.joinAll([...List.filled(30, 'a long folder'), 'a.ARW']);
    expect(logName(long), '"a.ARW" (path of ${long.length} characters)');
  });

  test('a file that does not open: size and first bytes, or why it cannot be read', () {
    final dir = Directory.systemTemp.createTempSync('lightkiln_file_facts_');
    addTearDown(() => deleteTempDir(dir));
    String write(List<int> bytes) => (File(p.join(dir.path, 'a.ARW'))..writeAsBytesSync(bytes)).path;

    expect(brokenFile(write('<!DOCTYPE html>'.codeUnits)), '15 B, starts with 3C 21 44 4F 43 54 59 50 45 20 68 74');
    expect(brokenFile(write([0xFF, 0xD8, ...Uint8List(2500000)])), '2.5 MB, starts with FF D8 00 00 00 00 00 00 00 00 00 00');
    expect(brokenFile(write([])), '0 B, starts with nothing');
    expect(brokenBytes(Uint8List.fromList([0x49, 0x49, 0x2A, 0])), '4 B, starts with 49 49 2A 00');
    expect(brokenFile(p.join(dir.path, 'gone.ARW')), startsWith('unreadable, '));
  });
}
