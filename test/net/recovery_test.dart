import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:file_transfer_plus/net/client.dart';
import 'package:file_transfer_plus/net/protocol.dart';
import 'package:file_transfer_plus/net/remote_path.dart';
import 'package:file_transfer_plus/net/security.dart';
import 'package:file_transfer_plus/net/server.dart';
import 'package:file_transfer_plus/net/transfers.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

const me = DeviceIdentity(id: 'client', name: 'Client');
const mib = 1024 * 1024;

/// TCP relay that can cut connections, standing in for flaky Wi-Fi.
class Relay {
  Relay._(this._listener, this._target);

  static Future<Relay> start(int target) async {
    final relay = Relay._(await ServerSocket.bind('127.0.0.1', 0), target);
    relay._listener.listen(relay._accept);
    return relay;
  }

  final ServerSocket _listener;
  final int _target;
  final Set<Socket> _sockets = {};

  /// Cut every connection once this many bytes have passed, then reset.
  int? cutAfter;
  bool offline = false;
  int passed = 0;

  int get port => _listener.port;

  Future<void> _accept(Socket client) async {
    if (offline) return client.destroy();
    final server = await Socket.connect('127.0.0.1', _target);
    _pipe(client, server);
    _pipe(server, client);
  }

  void _pipe(Socket from, Socket to) {
    _sockets.add(from);
    from.done.ignore();
    late final StreamSubscription<Uint8List> subscription;
    subscription = from.listen(
      (data) {
        passed += data.length;
        final limit = cutAfter;
        if (limit != null && passed >= limit) {
          cutAfter = null;
          return cut();
        }
        to.add(data);
        subscription.pause(to.flush().catchError((_) {}));
      },
      onDone: to.destroy,
      onError: (_) => to.destroy(),
    );
  }

  void cut() {
    for (final socket in _sockets) {
      socket.destroy();
    }
    _sockets.clear();
  }

  Future<void> close() async {
    cut();
    await _listener.close();
  }
}

void main() {
  late Directory temp;
  late FileServerHandle server;
  late Relay relay;
  late Endpoint endpoint;
  late TransferManager manager;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('ftplus');
    Directory(p.join(temp.path, 'shared')).createSync();
    Directory(p.join(temp.path, 'local')).createSync();
    server = await FileServerHandle.start(
      ServerConfig(
        identity: const DeviceIdentity(id: 'server', name: 'Server'),
        code: 'ABCD2345',
        rootPath: p.join(temp.path, 'shared'),
        port: 0,
      ),
    );
    relay = await Relay.start(server.port);
    endpoint = await Endpoint.pair(
      host: '127.0.0.1',
      port: relay.port,
      code: 'ABCD2345',
    );
    manager = TransferManager(
      self: me,
      maxSegments: 1,
      retryDelays: List.filled(3, const Duration(milliseconds: 100)),
    );
  });

  tearDown(() async {
    await manager.cancelAll();
    manager.dispose();
    await relay.close();
    await server.stop();
    await temp.delete(recursive: true);
  });

  File file(String side) => File(p.join(temp.path, side, 'a.bin'));

  TransferTask enqueue(TransferDirection direction) => manager.enqueue(
    endpoint: endpoint,
    direction: direction,
    localPath: file('local').path,
    remotePath: '/a.bin',
  );

  Future<void> until(bool Function() condition) async {
    final watch = Stopwatch()..start();
    while (!condition()) {
      if (watch.elapsed > const Duration(seconds: 20)) fail('Timed out');
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  for (final direction in TransferDirection.values) {
    test('${direction.name} resumes after a dropped connection', () async {
      const size = 80 * mib;
      final upload = direction == TransferDirection.upload;
      final data = Uint8List(size);
      for (var i = 0; i < size; i++) {
        data[i] = i * 31 + (i >> 12);
      }
      file(upload ? 'local' : 'shared').writeAsBytesSync(data);
      relay.cutAfter = 50 * mib;

      final task = enqueue(direction);
      await until(() => task.isFinished);
      expect(task.error, isNull);
      expect(relay.cutAfter, isNull, reason: 'the cut must have happened');
      expect(task.transferred, size);
      expect(
        file(upload ? 'shared' : 'local').readAsBytesSync(),
        orderedEquals(data),
      );
      // Only the interrupted 32 MiB block is sent twice, not all 50 MiB.
      expect(relay.passed, lessThan(size + 34 * mib));
    });
  }

  test('commits even if the idle control connection is gone', () async {
    file('local').writeAsBytesSync(Uint8List(40 * mib));
    final task = enqueue(TransferDirection.upload);
    await until(() => task.transferred > 0);
    relay.cut();
    await until(() => task.isFinished);
    expect(task.error, isNull);
    expect(file('shared').lengthSync(), 40 * mib);
  });

  test('gives up when the peer stays away, leaving nothing behind', () async {
    file('shared').writeAsBytesSync(Uint8List(40 * mib));
    final task = enqueue(TransferDirection.download);
    await until(() => task.transferred > 0);
    relay
      ..offline = true
      ..cut();
    await until(() => task.isFinished);
    expect(task.status, TransferStatus.failed);
    expect(Directory(p.join(temp.path, 'local')).listSync(), isEmpty);

    relay.offline = false;
    manager.retry(task);
    await until(() => task.isFinished);
    expect(task.status, TransferStatus.completed);
  });

  test('repeating a commit is harmless', () async {
    final client = await RemoteClient.connect(endpoint, me);
    addTearDown(client.close);
    final id = await client.beginUpload('/empty', 0, overwrite: false);
    await client.commitUpload(id, DateTime(2024));
    await client.commitUpload(id, DateTime(2024));
    expect((await client.list('/')).single.name, 'empty');
    expect(
      temp.listSync(recursive: true).where((e) => e.path.endsWith(partSuffix)),
      isEmpty,
    );
  });

  test('detects a man in the middle', () async {
    // Terminates TLS with its own certificate and relays the plaintext.
    final certificate = ServerCertificate.generate();
    final listener = await SecureServerSocket.bind(
      '127.0.0.1',
      0,
      certificate.context,
    );
    addTearDown(listener.close);
    listener.listen((victim) async {
      victim.done.ignore();
      final upstream = await SecureSocket.connect(
        '127.0.0.1',
        server.port,
        onBadCertificate: (_) => true,
      );
      upstream.done.ignore();
      upstream.listen(victim.add, onDone: victim.close, onError: (_) {});
      victim.listen(upstream.add, onDone: upstream.close, onError: (_) {});
    });
    await expectLater(
      RemoteClient.connect(
        Endpoint(host: '127.0.0.1', port: listener.port, key: endpoint.key),
        me,
      ),
      throwsA(isA<RemoteException>().having((e) => e.code, 'code', 'auth')),
    );
  });
}
