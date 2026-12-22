import 'dart:io';
import 'dart:math';

import 'package:file_transfer_plus/net/client.dart';
import 'package:file_transfer_plus/net/file_ops.dart';
import 'package:file_transfer_plus/net/protocol.dart';
import 'package:file_transfer_plus/net/remote_path.dart';
import 'package:file_transfer_plus/net/server.dart';
import 'package:file_transfer_plus/net/transfers.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

const me = DeviceIdentity(id: 'client', name: 'Client');
const code = 'ABCD2345';

Matcher throwsRemote(String errorCode) =>
    throwsA(isA<RemoteException>().having((e) => e.code, 'code', errorCode));

void main() {
  late Directory temp;
  late Directory shared;
  late Directory local;
  late FileServerHandle server;
  late Endpoint endpoint;
  late TransferManager manager;

  Future<void> startServer({bool readOnly = false}) async {
    server = await FileServerHandle.start(
      ServerConfig(
        identity: const DeviceIdentity(id: 'server', name: 'Server'),
        code: code,
        rootPath: shared.path,
        port: 0,
        readOnly: readOnly,
      ),
    );
    endpoint = await Endpoint.pair(
      host: '127.0.0.1',
      port: server.port,
      code: code,
    );
  }

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('ftplus');
    shared = await Directory(p.join(temp.path, 'shared')).create();
    local = await Directory(p.join(temp.path, 'local')).create();
    await startServer();
    manager = TransferManager(self: me, minSegmentSize: 1024 * 1024);
  });

  tearDown(() async {
    manager.dispose();
    await server.stop();
    await temp.delete(recursive: true);
  });

  List<int> randomBytes(int length) {
    final random = Random(length);
    return List.generate(length, (_) => random.nextInt(256));
  }

  Future<void> settle() async {
    while (manager.tasks.any((task) => !task.isFinished)) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }

  List<String> leftovers() => temp
      .listSync(recursive: true)
      .map((e) => e.path)
      .where((path) => path.endsWith(partSuffix))
      .toList();

  Future<TransferTask> transfer(
    TransferDirection direction,
    String name, {
    bool overwrite = false,
  }) async {
    final task = manager.enqueue(
      endpoint: endpoint,
      direction: direction,
      localPath: p.join(local.path, name),
      remotePath: '/$name',
      overwrite: overwrite,
    );
    await settle();
    return task;
  }

  for (final size in [0, 1, 3 * 1024 * 1024 + 7]) {
    test('round-trips a file of $size bytes', () async {
      final bytes = randomBytes(size);
      final source = File(p.join(local.path, 'a.bin'))..writeAsBytesSync(bytes);
      source.setLastModifiedSync(DateTime(2020, 5, 17));

      final up = await transfer(TransferDirection.upload, 'a.bin');
      expect(up.error, isNull);
      expect(File(p.join(shared.path, 'a.bin')).readAsBytesSync(), bytes);

      source.deleteSync();
      final down = await transfer(TransferDirection.download, 'a.bin');
      expect(down.error, isNull);
      expect(source.readAsBytesSync(), bytes);
      expect(source.lastModifiedSync(), DateTime(2020, 5, 17));
      expect(down.transferred, size);
      expect(down.progress, 1);
      expect(leftovers(), isEmpty);
    });
  }

  test('only overwrites when asked', () async {
    File(p.join(local.path, 'a')).writeAsStringSync('new');
    final target = File(p.join(shared.path, 'a'))..writeAsStringSync('old');
    final refused = await transfer(TransferDirection.upload, 'a');
    expect(refused.errorCode, 'exists');
    expect(target.readAsStringSync(), 'old');
    await transfer(TransferDirection.upload, 'a', overwrite: true);
    expect(target.readAsStringSync(), 'new');
  });

  test('transfers folders in both directions', () async {
    File(p.join(local.path, 'src', 'x', 'deep.txt'))
      ..createSync(recursive: true)
      ..writeAsStringSync('deep');
    Directory(p.join(local.path, 'src', 'empty')).createSync();
    await manager.enqueueUploadFolder(
      endpoint: endpoint,
      localDir: p.join(local.path, 'src'),
      remoteDir: '/dst',
    );
    await settle();
    expect(Directory(p.join(shared.path, 'dst', 'empty')).existsSync(), isTrue);

    await manager.enqueueDownloadFolder(
      endpoint: endpoint,
      remoteDir: '/dst',
      localDir: p.join(local.path, 'back'),
    );
    await settle();
    expect(
      File(p.join(local.path, 'back', 'x', 'deep.txt')).readAsStringSync(),
      'deep',
    );
    expect(Directory(p.join(local.path, 'back', 'empty')).existsSync(), isTrue);
  });

  test('cancelling leaves no partial files, and retry works', () async {
    File(p.join(shared.path, 'big')).openSync(mode: FileMode.write)
      ..truncateSync(300 * 1024 * 1024)
      ..closeSync();
    final task = manager.enqueue(
      endpoint: endpoint,
      direction: TransferDirection.download,
      localPath: p.join(local.path, 'big'),
      remotePath: '/big',
    );
    while (task.transferred == 0) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    manager.cancel(task);
    await settle();
    expect(task.status, TransferStatus.cancelled);
    expect(local.listSync(), isEmpty);

    manager.retry(task);
    await settle();
    expect(task.status, TransferStatus.completed);
    expect(File(task.localPath).lengthSync(), 300 * 1024 * 1024);
  });

  test('cancelAll waits until partial files are gone', () async {
    File(p.join(shared.path, 'big')).openSync(mode: FileMode.write)
      ..truncateSync(300 * 1024 * 1024)
      ..closeSync();
    final task = manager.enqueue(
      endpoint: endpoint,
      direction: TransferDirection.download,
      localPath: p.join(local.path, 'big'),
      remotePath: '/big',
    );
    while (task.transferred == 0) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    await manager.cancelAll();
    expect(local.listSync(), isEmpty);
  });

  test('rejects a wrong code and locks out repeated guesses', () async {
    final wrong = await Endpoint.pair(
      host: '127.0.0.1',
      port: server.port,
      code: 'WRONG',
    );
    for (var i = 0; i < 5; i++) {
      await expectLater(RemoteClient.connect(wrong, me), throwsRemote('auth'));
    }
    await expectLater(
      RemoteClient.connect(endpoint, me),
      throwsRemote('locked'),
    );
  });

  test('confines peers to the shared folder', () async {
    File(p.join(temp.path, 'secret')).writeAsStringSync('secret');
    Link(p.join(shared.path, 'escape')).createSync(temp.path);
    Link(p.join(shared.path, 'dangling')).createSync(p.join(temp.path, 'new'));
    final client = await RemoteClient.connect(endpoint, me);
    addTearDown(client.close);

    await expectLater(client.list('/..'), throwsRemote('bad_path'));
    await expectLater(
      client.statFile('/escape/secret'),
      throwsRemote('denied'),
    );
    for (final path in ['/escape/evil', '/dangling']) {
      await expectLater(
        client.beginUpload(path, 1, overwrite: true),
        throwsRemote('denied'),
      );
    }
    expect(await client.list('/'), isEmpty);
  }, skip: Platform.isWindows ? 'symlinks need privileges' : false);

  test('renames, copies and deletes on the peer', () async {
    final client = await RemoteClient.connect(endpoint, me);
    addTearDown(client.close);
    String at(String a, [String? b, String? c]) => p.join(shared.path, a, b, c);
    File(at('dir', 'sub', 'a.txt'))
      ..createSync(recursive: true)
      ..writeAsStringSync('a')
      ..setLastModifiedSync(DateTime(2020));

    await client.copy('/dir', '/copy');
    expect(File(at('copy', 'sub', 'a.txt')).readAsStringSync(), 'a');
    expect(File(at('copy', 'sub', 'a.txt')).lastModifiedSync(), DateTime(2020));
    await client.rename('/copy/sub/a.txt', '/copy/b.txt');
    expect(File(at('copy', 'b.txt')).existsSync(), isTrue);

    await expectLater(client.rename('/copy', '/dir'), throwsRemote('exists'));
    await expectLater(client.copy('/copy', '/dir'), throwsRemote('exists'));
    await expectLater(client.copy('/dir', '/dir/x'), throwsRemote('bad_path'));
    await expectLater(client.delete('/nope'), throwsRemote('not_found'));
    for (final path in ['/', '//', '']) {
      await expectLater(client.delete(path), throwsRemote('denied'));
    }
    await expectLater(client.delete('/../x'), throwsRemote('bad_path'));

    await client.delete('/dir');
    await client.delete('/copy/b.txt');
    expect(shared.listSync(recursive: true).map((e) => e.path), [
      at('copy'),
      at('copy', 'sub'),
    ]);
  });

  test('deleting and copying never follow links', () async {
    final outside = Directory(p.join(temp.path, 'outside'))..createSync();
    final precious = File(p.join(outside.path, 'precious'))..createSync();
    final folder = Directory(p.join(shared.path, 'dir'))..createSync();
    Link(p.join(folder.path, 'link')).createSync(outside.path);
    final client = await RemoteClient.connect(endpoint, me);
    addTearDown(client.close);
    await client.copy('/dir', '/copy');
    expect(
      FileSystemEntity.isLinkSync(p.join(shared.path, 'copy', 'link')),
      isTrue,
    );
    await expectLater(client.delete('/dir/link'), throwsRemote('denied'));
    await client.delete('/dir');
    expect(folder.existsSync(), isFalse);

    // The same for the local pane, which may also delete the link itself.
    await deleteEntity(p.join(shared.path, 'copy', 'link'));
    expect(shared.listSync(recursive: true), hasLength(1));
    expect(precious.existsSync(), isTrue);
  }, skip: Platform.isWindows ? 'symlinks need privileges' : false);

  test('a failed copy leaves nothing behind', () async {
    final folder = Directory(p.join(shared.path, 'dir'))..createSync();
    File(p.join(folder.path, 'a')).createSync();
    final secret = File(p.join(folder.path, 'secret'))..createSync();
    Process.runSync('chmod', ['000', secret.path]);
    final client = await RemoteClient.connect(endpoint, me);
    addTearDown(client.close);
    await expectLater(client.copy('/dir', '/copy'), throwsRemote('io'));
    expect(shared.listSync(), hasLength(1));
  }, skip: !Platform.isLinux);

  test('refuses to commit an incomplete upload', () async {
    final client = await RemoteClient.connect(endpoint, me);
    addTearDown(client.close);
    final id = await client.beginUpload('/a', 10, overwrite: false);
    await expectLater(
      client.commitUpload(id, DateTime.now()),
      throwsRemote('incomplete'),
    );
    await client.abortUpload(id);
    expect(leftovers(), isEmpty);
  });

  test('read-only shares reject writes', () async {
    await server.stop();
    await startServer(readOnly: true);
    final client = await RemoteClient.connect(endpoint, me);
    addTearDown(client.close);
    await expectLater(
      client.beginUpload('/a', 1, overwrite: false),
      throwsRemote('read_only'),
    );
    await expectLater(client.createDirectory('/d'), throwsRemote('read_only'));
    await expectLater(client.delete('/d'), throwsRemote('read_only'));
    await expectLater(client.rename('/d', '/e'), throwsRemote('read_only'));
    await expectLater(client.copy('/d', '/e'), throwsRemote('read_only'));
  });

  test('recognises unsafe names', () {
    for (final name in ['', '.', '..', 'a/b', 'a\x00']) {
      expect(isSafeName(name, windows: false), isFalse, reason: name);
    }
    for (final name in ['a:b', r'a\b', 'CON', 'nul.txt', 'x.']) {
      expect(isSafeName(name, windows: true), isFalse, reason: name);
    }
    expect(isSafeName('Überfile (1).txt', windows: true), isTrue);
  });
}
