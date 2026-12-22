import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import 'file_ops.dart';
import 'list_folder.dart';
import 'log.dart';
import 'protocol.dart';
import 'remote_path.dart';
import 'security.dart';

class ServerConfig {
  const ServerConfig({
    required this.identity,
    required this.code,
    required this.rootPath,
    this.port = defaultTcpPort,
    this.readOnly = false,
  });

  final DeviceIdentity identity;
  final String code;

  /// Folder that authenticated peers can browse and write to.
  final String rootPath;

  /// 0 picks a free port.
  final int port;
  final bool readOnly;
}

/// A nearby device asking for access, to be shown to the user.
class PairingRequest {
  const PairingRequest({
    required this.name,
    required this.address,
    required this.number,
    required this.respond,
  });

  final String name;
  final String address;

  /// Must match the number shown on the other device.
  final String number;
  final void Function(bool allow) respond;
}

/// Handle to a [FileServer] running in its own isolate.
class FileServerHandle {
  FileServerHandle._(this.port, this._isolate, this._control, this._events);

  final int port;
  final Isolate _isolate;
  final SendPort _control;
  final ReceivePort _events;

  static Future<FileServerHandle> start(
    ServerConfig config, {
    LogSink? onLog,
    void Function(PairingRequest? request)? onPairing,
  }) async {
    final events = ReceivePort();
    final ready = Completer<(int, SendPort)>();
    SendPort? answers;
    events.listen((message) {
      switch (message) {
        case LogEntry():
          onLog?.call(message);
        case (:final String name, :final String address, :final String number):
          onPairing?.call(
            PairingRequest(
              name: name,
              address: address,
              number: number,
              respond: (allow) => answers?.send((number: number, allow: allow)),
            ),
          );
        case null: // The request was withdrawn, answered or timed out.
          onPairing?.call(null);
        case (final int port, final SendPort control):
          answers = control;
          ready.complete((port, control));
        case final String error when !ready.isCompleted:
          ready.completeError(ProtocolException(error));
      }
    });
    final isolate = await Isolate.spawn(_run, (config, events.sendPort));
    try {
      final (port, control) = await ready.future;
      return FileServerHandle._(port, isolate, control, events);
    } on Object {
      events.close();
      rethrow;
    }
  }

  static Future<void> _run((ServerConfig, SendPort) args) async {
    final (config, events) = args;
    final FileServer server;
    final control = ReceivePort();
    final messages = control.asBroadcastStream();
    try {
      server = await FileServer.bind(
        config,
        onLog: events.send,
        approve: (peer, address, number, gone) async {
          events.send((name: peer.name, address: address, number: number));
          try {
            return await Future.any([
              messages
                  .where(
                    (m) =>
                        m is ({String number, bool allow}) &&
                        m.number == number,
                  )
                  .map((m) => (m as ({String number, bool allow})).allow)
                  .first,
              gone.then((_) => false),
            ]).timeout(approvalTimeout, onTimeout: () => false);
          } finally {
            events.send(null);
          }
        },
      );
    } on IOException catch (e) {
      control.close();
      events.send('Cannot start server: $e');
      return;
    }
    events.send((server.port, control.sendPort));
    final done = await messages.firstWhere((m) => m is SendPort) as SendPort;
    await server.close();
    control.close();
    done.send(null);
  }

  Future<void> stop() async {
    final done = ReceivePort();
    _control.send(done.sendPort);
    await done.first.timeout(const Duration(seconds: 5), onTimeout: () => null);
    _isolate.kill();
    _events.close();
  }
}

/// Asks the user whether [peer] may connect. [gone] completes when the peer
/// gives up.
typedef PairingApproval = Future<bool> Function(
  DeviceIdentity peer,
  String address,
  String number,
  Future<void> gone,
);

/// Serves one shared folder. Operations, all JSON requests:
///   list {path}                      -> {entries: [{name, dir, link, size, mtime}]}
///   stat {path}                      -> {dir, size, mtime}
///   mkdir {path}                     -> {}
///   rename {path, to}                -> {}
///   delete {path}                    -> {working: true}..., {}
///   copy {path, to}                  -> {working: true}..., {}
///   get {path, offset, length}       -> {size, mtime}, data..., {}
///   put_begin {path, size, overwrite} -> {upload}
///   put {upload, offset, length}, data..., {} -> {}
///   put_commit {upload, mtime}       -> {}
///   put_abort {upload}               -> {}
/// Failures are answered with {error, message}.
class FileServer {
  FileServer._(
    this._config,
    this._root,
    this._socket,
    this._onLog,
    this._approve,
  ) : _key = derivePairingKeySync(_config.code),
      _certificate = ServerCertificate.generate();

  static const _maxConnections = 64;
  static const _workingInterval = Duration(seconds: 5);
  static const _idleTimeout = Duration(minutes: 5);
  static const _maxFailures = 5;
  static const _lockout = Duration(minutes: 1);

  final ServerConfig _config;
  final SharedRoot _root;
  final ServerSocket _socket;
  final LogSink _onLog;
  final PairingApproval _approve;
  bool _approving = false;
  final Uint8List _key;
  final ServerCertificate _certificate;
  int _open = 0;

  /// Recent commits, so that a client that lost our answer can ask again.
  final Set<String> _committed = {};
  final Set<FrameConnection> _connections = {};
  final Map<String, _Upload> _uploads = {};
  final Map<String, (int, DateTime)> _failures = {};
  late final Timer _sweeper;

  int get port => _socket.port;

  static Future<FileServer> bind(
    ServerConfig config, {
    required LogSink onLog,
    required PairingApproval approve,
  }) async {
    final root = await SharedRoot.open(config.rootPath);
    final socket = await ServerSocket.bind(
      InternetAddress.anyIPv4,
      config.port,
    );
    final server = FileServer._(config, root, socket, onLog, approve);
    socket.listen(server._accept);
    server._sweeper = Timer.periodic(
      const Duration(minutes: 1),
      (_) => server._sweep(),
    );
    onLog(LogEntry('Sharing ${root.path} on TCP port ${socket.port}'));
    return server;
  }

  Future<void> close() async {
    _sweeper.cancel();
    await _socket.close();
    for (final connection in _connections.toList()) {
      connection.destroy();
    }
    for (final id in _uploads.keys.toList()) {
      await _discard(id);
    }
  }

  void _sweep() {
    final now = DateTime.now();
    _failures.removeWhere((_, f) => now.difference(f.$2) > _lockout);
    for (final MapEntry(:key, :value) in _uploads.entries.toList()) {
      if (value.writers == 0 && now.difference(value.touched) > _idleTimeout) {
        unawaited(_discard(key));
      }
    }
  }

  Future<void> _accept(Socket socket) async {
    final String address;
    try {
      address = socket.remoteAddress.address;
    } on SocketException {
      socket.destroy();
      return;
    }
    if (_open >= _maxConnections) {
      socket.destroy();
      return;
    }
    _open++;
    FrameConnection? connection;
    try {
      connection = await FrameConnection.accept(socket, _certificate.context);
      _connections.add(connection);
      final peer = await _authenticate(connection, address);
      if (peer == null) return; // Paired; the client reconnects with the key.
      while (true) {
        final Frame frame;
        try {
          frame = await connection.readFrame(timeout: _idleTimeout);
        } on Object {
          break; // Peer hung up or went idle.
        }
        await _handle(connection, frame.json, '${peer.name} ($address)');
      }
    } on Object catch (e) {
      _onLog(LogEntry('$address: ${_describe(e).message}', LogLevel.error));
    } finally {
      _open--;
      _connections.remove(connection);
      connection?.destroy();
    }
  }

  Future<DeviceIdentity?> _authenticate(
    FrameConnection connection,
    String address,
  ) async {
    try {
      final failure = _failures[address];
      if (failure != null &&
          failure.$1 >= _maxFailures &&
          DateTime.now().difference(failure.$2) < _lockout) {
        // Consume the hello first; closing with unread data resets the
        // connection and the client would never see the reason.
        await connection
            .readFrame(maxLength: maxHandshakeFrame)
            .timeout(handshakeTimeout);
        throw const RemoteException(
          'locked',
          'Too many failed attempts; try again in a minute',
        );
      }
      final peer = await connection.acceptHandshake(
        _key,
        _certificate.fingerprint,
        _config.identity,
        approve: (peer, number, gone) async {
          // One prompt at a time, so that nobody can flood the screen.
          if (_approving) {
            throw const RemoteException('busy', 'The other device is busy');
          }
          _approving = true;
          try {
            _onLog(LogEntry('${peer.name} ($address) asks to connect'));
            return await _approve(peer, address, number, gone);
          } finally {
            _approving = false;
          }
        },
      );
      _failures.remove(address);
      return peer;
    } on RemoteException catch (e) {
      if (e.code == 'auth' || e.code == 'denied') {
        _failures[address] = (
          (_failures[address]?.$1 ?? 0) + 1,
          DateTime.now(),
        );
      }
      await _sendError(connection, e);
      rethrow;
    }
  }

  static Future<void> _sendError(FrameConnection c, RemoteException e) =>
      c.sendJson({'error': e.code, 'message': e.message});

  /// Hides local paths from peers.
  static RemoteException _describe(Object error) => switch (error) {
    RemoteException() => error,
    FileSystemException(:final osError) => RemoteException(
      'io',
      osError?.message ?? 'File system error',
    ),
    ProtocolException(:final message) => RemoteException('protocol', message),
    TimeoutException() => const RemoteException('timeout', 'Timed out'),
    SocketException() => const RemoteException('socket', 'Connection lost'),
    TlsException() => const RemoteException('tls', 'TLS handshake failed'),
    _ => const RemoteException('internal', 'Internal error'),
  };

  Future<void> _handle(
    FrameConnection c,
    Map<String, Object?> request,
    String peer,
  ) async {
    try {
      switch (request) {
        case {'op': 'list', 'path': final String path}:
          await c.sendJson({'entries': await _list(path)});
        case {'op': 'stat', 'path': final String path}:
          await c.sendJson(await _stat(path));
        case {'op': 'mkdir', 'path': final String path}:
          _checkWritable();
          await Directory(await _root.resolve(path)).create(recursive: true);
          await c.sendJson({});
        case {'op': 'rename', 'path': final String path, 'to': final String to}:
          await renameEntity(await _changeable(path), await _changeable(to));
          await c.sendJson({});
          _onLog(LogEntry('$peer renamed $path to $to'));
        case {'op': 'delete', 'path': final String path}:
          await _whileWorking(c, deleteEntity(await _changeable(path)));
          await c.sendJson({});
          _onLog(LogEntry('$peer deleted $path'));
        case {'op': 'copy', 'path': final String path, 'to': final String to}:
          final target = await _changeable(to);
          await _whileWorking(c, copyEntity(await _root.resolve(path), target));
          await c.sendJson({});
          _onLog(LogEntry('$peer copied $path to $to'));
        case {
          'op': 'get',
          'path': final String path,
          'offset': final int offset,
          'length': final int length,
        }:
          await _get(c, path, offset, length);
          if (offset == 0) _onLog(LogEntry('$peer downloads $path'));
        case {
          'op': 'put_begin',
          'path': final String path,
          'size': final int size,
          'overwrite': final bool overwrite,
        }:
          final id = await _putBegin(path, size, overwrite);
          await c.sendJson({'upload': id});
          _onLog(LogEntry('$peer uploads $path'));
        case {
          'op': 'put',
          'upload': final String id,
          'offset': final int offset,
          'length': final int length,
        }:
          await _put(c, id, offset, length);
        case {
          'op': 'put_commit',
          'upload': final String id,
          'mtime': final int mtime,
        }:
          if (!_committed.contains(id)) {
            final path = await _putCommit(id, mtime);
            _onLog(LogEntry('Received $path from $peer', LogLevel.success));
          }
          await c.sendJson({});
        case {'op': 'put_abort', 'upload': final String id}:
          await _discard(id);
          await c.sendJson({});
        default:
          throw const RemoteException('bad_request', 'Unknown request');
      }
    } on RemoteException catch (e) {
      await _sendError(c, e);
    } on FileSystemException catch (e) {
      await _sendError(c, _describe(e));
    }
  }

  void _checkWritable() {
    if (_config.readOnly) {
      throw const RemoteException('read_only', 'This share is read-only');
    }
  }

  /// Resolves a path to be changed, which cannot be the shared folder itself.
  Future<String> _changeable(String path) async {
    _checkWritable();
    final local = await _root.resolve(path);
    if (p.equals(local, _root.path)) {
      throw const RemoteException(
        'denied',
        'The shared folder itself cannot be changed',
      );
    }
    return local;
  }

  /// Keeps the client from timing out until [work] is done.
  Future<void> _whileWorking(FrameConnection c, Future<void> work) async {
    var done = false;
    final finished = work.whenComplete(() => done = true);
    // Reported below, unless the client is gone by then.
    finished.ignore();
    while (true) {
      await Future.any([finished, Future<void>.delayed(_workingInterval)]);
      if (done) return finished;
      await c.sendJson({'working': true});
    }
  }

  Future<List<Map<String, Object?>>> _list(String path) async {
    final entries = <Map<String, Object?>>[];
    for (final entity in await listFolder(await _root.resolve(path))) {
      final name = entryName(entity.path);
      if (name.endsWith(partSuffix)) continue;
      final isLink = entity is Link;
      if (isLink && !await _root.contains(entity.path)) continue;
      final stat = await FileStat.stat(entity.path);
      final isDirectory = stat.type == FileSystemEntityType.directory;
      if (!isDirectory && stat.type != FileSystemEntityType.file) continue;
      entries.add({
        'name': name,
        'dir': isDirectory,
        'link': isLink,
        'size': isDirectory ? 0 : stat.size,
        'mtime': stat.modified.millisecondsSinceEpoch,
      });
    }
    return entries;
  }

  Future<Map<String, Object?>> _stat(String path) async {
    final stat = await FileStat.stat(await _root.resolve(path));
    if (stat.type == FileSystemEntityType.notFound) {
      throw const RemoteException('not_found', 'No such file or folder');
    }
    return {
      'dir': stat.type == FileSystemEntityType.directory,
      'size': stat.size,
      'mtime': stat.modified.millisecondsSinceEpoch,
    };
  }

  Future<void> _get(
    FrameConnection c,
    String path,
    int offset,
    int length,
  ) async {
    final local = await _root.resolve(path);
    final stat = await FileStat.stat(local);
    if (stat.type != FileSystemEntityType.file) {
      throw const RemoteException('not_found', 'No such file');
    }
    if (offset < 0 || length < 0 || offset + length > stat.size) {
      throw const RemoteException('bad_range', 'Range is outside the file');
    }
    final file = await File(local).open();
    try {
      await file.setPosition(offset);
      await c.sendJson({
        'size': stat.size,
        'mtime': stat.modified.millisecondsSinceEpoch,
      });
      var remaining = length;
      while (remaining > 0) {
        final chunk = await file.read(min(chunkSize, remaining));
        if (chunk.isEmpty) {
          throw const RemoteException('changed', 'File shrank during transfer');
        }
        await c.sendData(chunk);
        remaining -= chunk.length;
      }
      await c.sendJson({});
    } finally {
      await file.close();
    }
  }

  Future<String> _putBegin(String path, int size, bool overwrite) async {
    _checkWritable();
    if (size < 0) throw const RemoteException('bad_request', 'Invalid size');
    final target = await _root.resolve(path);
    await _checkTarget(target, overwrite);
    await Directory(p.dirname(target)).create(recursive: true);
    final id = randomToken();
    final temp = File(p.join(p.dirname(target), '.$id$partSuffix'));
    final file = await temp.open(mode: FileMode.write);
    _uploads[id] = _Upload(path, target, temp, size, overwrite);
    try {
      await file.truncate(size);
    } on FileSystemException {
      await file.close();
      await _discard(id);
      rethrow;
    }
    await file.close();
    return id;
  }

  static Future<void> _checkTarget(String target, bool overwrite) async {
    switch (await FileSystemEntity.type(target)) {
      case FileSystemEntityType.notFound:
        return;
      case FileSystemEntityType.file when overwrite:
        return;
      case FileSystemEntityType.file:
        throw const RemoteException('exists', 'File already exists');
      default:
        throw const RemoteException('exists', 'Target is not a regular file');
    }
  }

  Future<void> _put(
    FrameConnection c,
    String id,
    int offset,
    int length,
  ) async {
    final upload = _uploads[id];
    final valid =
        upload != null &&
        offset >= 0 &&
        length >= 0 &&
        offset + length <= upload.size;
    // The client streams without waiting, so on failure keep consuming its
    // data and report the error once it is ready to listen.
    Object? failure = valid
        ? null
        : const RemoteException('bad_request', 'Unknown upload or range');
    if (length < 0) throw failure!;
    RandomAccessFile? file;
    upload?.writers++;
    try {
      if (valid) {
        try {
          file = await upload.temp.open(mode: FileMode.writeOnlyAppend);
          await file.setPosition(offset);
        } on FileSystemException catch (e) {
          failure = e;
        }
      }
      var remaining = length;
      while (remaining > 0) {
        final frame = await c.readFrame(maxLength: chunkSize);
        final data = frame.payload;
        if (frame.type != FrameType.data ||
            data.isEmpty ||
            data.length > remaining) {
          throw const ProtocolException('Unexpected frame during upload');
        }
        remaining -= data.length;
        if (failure != null) continue;
        try {
          await file!.writeFrom(data);
        } on FileSystemException catch (e) {
          failure = e;
        }
      }
      await c.readReply();
    } finally {
      await file?.close();
      upload?.writers--;
      upload?.touched = DateTime.now();
    }
    if (failure != null) throw failure;
    upload!.received[offset] = length;
    await c.sendJson({});
  }

  Future<String> _putCommit(String id, int mtime) async {
    final upload = _uploads[id];
    if (upload == null || upload.writers > 0 || !upload.isComplete) {
      throw const RemoteException('incomplete', 'Upload is incomplete');
    }
    try {
      await _checkTarget(upload.target, upload.overwrite);
      await upload.temp.setLastModified(
        DateTime.fromMillisecondsSinceEpoch(mtime),
      );
      await upload.temp.rename(upload.target);
      _uploads.remove(id);
      _committed.add(id);
      if (_committed.length > 1000) _committed.remove(_committed.first);
      return upload.path;
    } on Object {
      await _discard(id);
      rethrow;
    }
  }

  Future<void> _discard(String id) async {
    final upload = _uploads.remove(id);
    if (upload == null) return;
    try {
      await upload.temp.delete();
    } on FileSystemException {
      // Already gone, or still open on Windows; nothing more to do.
    }
  }
}

class _Upload {
  _Upload(this.path, this.target, this.temp, this.size, this.overwrite);

  final String path;
  final String target;
  final File temp;
  final int size;
  final bool overwrite;

  /// Completely received ranges: offset -> length.
  final Map<int, int> received = {};
  int writers = 0;
  DateTime touched = DateTime.now();

  bool get isComplete {
    var end = 0;
    for (final offset in received.keys.toList()..sort()) {
      if (offset > end) return false;
      end = max(end, offset + received[offset]!);
    }
    return end == size;
  }
}
