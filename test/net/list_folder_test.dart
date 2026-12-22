import 'dart:io';

import 'package:file_transfer_plus/net/list_folder.dart';
import 'package:file_transfer_plus/net/remote_path.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const mounts =
      'tmpfs /storage tmpfs rw 0 0\n'
      '/dev/fuse /storage/emulated fuse rw 0 0\n'
      '/dev/fuse /storage/12AB-34CD fuse rw 0 0\n'
      '/dev/fuse /storage/emulated/0/Android/data fuse rw 0 0\n';

  test('known folders lead from / to the storage', () {
    expect(knownFolders('/', mounts), containsAll(['/storage', '/sdcard']));
    expect(knownFolders('/storage', mounts), {
      '/storage/emulated',
      '/storage/12AB-34CD',
    });
    expect(knownFolders('/storage/emulated', mounts), {'/storage/emulated/0'});
    expect(knownFolders('/storage/emulated/0', mounts), isEmpty);
  });

  test('/ can be shared', () async {
    await Directory('/').create(recursive: true);
    final root = await SharedRoot.open('/');
    expect(await root.resolve('/usr/bin'), '/usr/bin');
    expect(await root.resolve('/'), '/');
  }, skip: !Platform.isLinux);
}
