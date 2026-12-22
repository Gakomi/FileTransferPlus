import 'dart:io';

import 'package:file_transfer_plus/app/app_model.dart';
import 'package:file_transfer_plus/net/client.dart';
import 'package:file_transfer_plus/net/list_folder.dart';
import 'package:file_transfer_plus/net/protocol.dart';
import 'package:file_transfer_plus/net/remote_path.dart';
import 'package:file_transfer_plus/net/server.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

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

  test('sharing everything uses real paths', () {
    expect(systemPath('/', windows: false), '/');
    expect(systemPath('/home/deck', windows: false), '/home/deck');
    expect(systemPath('/', windows: true), '/');
    expect(systemPath('/C:', windows: true), r'C:\');
    expect(systemPath('/D:/Games/a.txt', windows: true), r'D:\Games\a.txt');
    for (final path in ['/Users', '/C:/..', '/C:/a:b', r'/\\host/x']) {
      expect(
        () => systemPath(path, windows: true),
        throwsA(isA<RemoteException>()),
        reason: path,
      );
    }
    expect(
      () => systemPath('/a/../b', windows: false),
      throwsA(isA<RemoteException>()),
    );
  });

  test('a server sharing / lists the real root', () async {
    final server = await FileServerHandle.start(
      const ServerConfig(
        identity: DeviceIdentity(id: 's', name: 'Server'),
        code: 'ABCD2345',
        rootPath: everything,
        port: 0,
        readOnly: true,
      ),
    );
    addTearDown(server.stop);
    final client = await RemoteClient.connect(
      await Endpoint.pair(
        host: '127.0.0.1',
        port: server.port,
        code: 'ABCD2345',
      ),
      const DeviceIdentity(id: 'c', name: 'Client'),
    );
    addTearDown(client.close);
    Future<Set<String>> names(String path) async => {
      for (final entry in await client.list(path)) entry.name,
    };
    expect(await names('/'), containsAll(['usr', 'etc', 'home', 'proc']));
    expect(await names('/usr/bin'), contains('env'));
    expect(await names('/dev'), isNotEmpty);
    await expectLater(
      client.list('/proc/1/fd'),
      throwsA(
        isA<RemoteException>().having(
          (e) => e.message,
          'message',
          'Permission denied',
        ),
      ),
    );
    // The connection survives the refusal.
    expect(await names('/usr'), contains('bin'));
  }, skip: !Platform.isLinux);

  test('the old default share is dropped once', () async {
    SharedPreferences.setMockInitialValues({'shareFolder': '/old'});
    final preferences = await SharedPreferences.getInstance();
    await AppModel.dropOldShare(preferences, ['/old']);
    expect(preferences.getString('shareFolder'), isNull);
    await preferences.setString('shareFolder', '/old');
    await AppModel.dropOldShare(preferences, ['/old']);
    expect(preferences.getString('shareFolder'), '/old');
  });

  test('a chosen share is kept', () async {
    SharedPreferences.setMockInitialValues({'shareFolder': '/mine'});
    final preferences = await SharedPreferences.getInstance();
    await AppModel.dropOldShare(preferences, ['/old']);
    expect(preferences.getString('shareFolder'), '/mine');
  });
}
