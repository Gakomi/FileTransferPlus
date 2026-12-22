import 'dart:io';

import 'package:cross_file_io/cross_file_io.dart';
import 'package:desktop_drop/desktop_drop.dart';
import 'package:file_transfer_plus/ui/external_drop.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  setUpAll(CrossFileIO.registerWith);

  test('takes dropped files and folders, and reports the rest', () async {
    final temp = await Directory.systemTemp.createTemp('drop');
    addTearDown(() => temp.delete(recursive: true));
    final file = File(p.join(temp.path, 'a b.txt'))..writeAsStringSync('hi');
    final skipped = <String>[];
    final items = await droppedItems([
      DropFileItem.fromPath(file.path),
      // File managers may report a folder as a file.
      DropFileItem.fromPath(temp.path),
      DropFileItem.fromPath(p.join(temp.path, 'gone')),
      DropFileItem.fromPath(file.path, name: 'mail.eml', isPromised: true),
      const DropStringItem(mimeType: 'text/plain', value: 'text'),
    ], skipped.add);
    expect(items.map((i) => (i.path, i.isDirectory, i.size)), [
      (file.path, false, 2),
      (temp.path, true, 0),
    ]);
    expect(skipped, ['gone', 'mail.eml']);
  });
}
