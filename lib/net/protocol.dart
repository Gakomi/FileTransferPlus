import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import 'security.dart';

// Wire format, inside TLS: [type: u8][length: u32 big-endian][payload].
//
// Handshake (client -> server unless noted):
//   hello {magic, v, id, name, nonce}
//   server: {v, id, name, nonce}
//   {mac: HMAC(key, "client" | clientNonce | serverNonce | cert)}
//   server: {mac: HMAC(key, "server" | clientNonce | serverNonce | cert)}
// Without a key, a client can ask the person at the server for it:
//   hello {magic, v, id, name, pair: SHA-256(nonce)}
//   server: {v, id, name, nonce}
//   {nonce}
//   server, once approved: {key}
// Both screens show a number derived from the nonces and cert. The client
// commits to its nonce first, so a man in the middle cannot make them match.
//
// Then one JSON request at a time; see server.dart for the operations.
// key is derived from the pairing code and cert is the SHA-256 fingerprint of
// the server certificate; see security.dart. TLS also protects the integrity
// of file data, so there are no separate checksums.

const protocolMagic = 'FTPLUS';
const protocolVersion = 2;
const defaultTcpPort = 45455;
const defaultDiscoveryPort = 45454;

const chunkSize = 256 * 1024;
const maxJsonFrame = 16 * 1024 * 1024;
const maxHandshakeFrame = 4096;

const connectTimeout = Duration(seconds: 8);
const handshakeTimeout = Duration(seconds: 10);
const ioTimeout = Duration(seconds: 30);
const approvalTimeout = Duration(seconds: 60);

class ProtocolException implements Exception {
  const ProtocolException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// An error reported by, or to be reported to, the peer.
class RemoteException implements Exception {
  const RemoteException(this.code, this.message);
  final String code;
  final String message;

  /// Whether repeating the operation on a new connection may succeed.
  bool get isTransient =>
      const {'network', 'timeout', 'socket', 'protocol'}.contains(code);

  @override
  String toString() => message;
}

/// Whether [error] is a connection problem rather than a definite refusal.
bool isTransientError(Object error) => switch (error) {
  RemoteException() => error.isTransient,
  FileSystemException() => false,
  IOException() || TimeoutException() || ProtocolException() => true,
  _ => false,
};

class DeviceIdentity {
  const DeviceIdentity({required this.id, required this.name});

  factory DeviceIdentity.generate(String name) =>
      DeviceIdentity(id: randomToken(), name: name);

  final String id;
  final String name;
}

/// Everything needed to open connections to a peer.
class Endpoint {
  const Endpoint({required this.host, required this.port, required this.key});

  /// Derives the key from the peer's pairing [code].
  static Future<Endpoint> pair({
    required String host,
    required String code,
    int port = defaultTcpPort,
  }) async =>
      Endpoint(host: host, port: port, key: await derivePairingKey(code));

  final String host;
  final int port;
  final Uint8List key;

  @override
  String toString() => '$host:$port';
}

String randomToken([int bytes = 16]) {
  final random = Random.secure();
  return base64Url
      .encode(List.generate(bytes, (_) => random.nextInt(256)))
      .replaceAll('=', '');
}

/// Eight characters without look-alikes (about 40 bits).
String generatePairingCode() {
  const alphabet = 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
  final random = Random.secure();
  return List.generate(8, (_) => alphabet[random.nextInt(32)]).join();
}

String _mac(
  Uint8List key,
  String role,
  String clientNonce,
  String serverNonce,
  String certificate,
) => Hmac(sha256, key)
    .convert(utf8.encode('$role|$clientNonce|$serverNonce|$certificate'))
    .toString();

/// Six digits for people to compare on both screens while pairing.
String _comparisonNumber(
  String clientNonce,
  String serverNonce,
  String certificate,
) {
  final digest = sha256.convert(
    utf8.encode('compare|$clientNonce|$serverNonce|$certificate'),
  );
  final value = ByteData.sublistView(Uint8List.fromList(digest.bytes))
      .getUint32(0);
  final digits = '${value % 1000000}'.padLeft(6, '0');
  return '${digits.substring(0, 3)} ${digits.substring(3)}';
}

bool _sameMac(String expected, Object? actual) {
  if (actual is! String || actual.length != expected.length) return false;
  var diff = 0;
  for (var i = 0; i < expected.length; i++) {
    diff |= expected.codeUnitAt(i) ^ actual.codeUnitAt(i);
  }
  return diff == 0;
}

enum FrameType { json, data }

class Frame {
  Frame(this.type, this.payload);
  final FrameType type;
  final Uint8List payload;

  Map<String, Object?> get json {
    if (type != FrameType.json) {
      throw const ProtocolException('Expected a control frame');
    }
    try {
      return jsonDecode(utf8.decode(payload)) as Map<String, Object?>;
    } on Object {
      throw const ProtocolException('Malformed control frame');
    }
  }
}

/// Framed, back-pressured view of a TCP socket.
class FrameConnection {
  FrameConnection(this.socket) : _input = StreamIterator(socket) {
    // Write errors also surface through flush(); this avoids an unhandled one.
    unawaited(socket.done.then((_) {}, onError: (_) {}));
  }

  final SecureSocket socket;
  final StreamIterator<Uint8List> _input;
  Uint8List _buffer = Uint8List(0);
  int _offset = 0;

  static Future<FrameConnection> connect(
    Endpoint endpoint,
    DeviceIdentity self,
  ) async {
    final connection = await _open(endpoint.host, endpoint.port);
    try {
      await connection
          ._clientHandshake(endpoint.key, self)
          .timeout(handshakeTimeout);
      return connection;
    } on Object {
      connection.destroy();
      rethrow;
    }
  }

  /// Asks who is listening, without authenticating either side. Only good for
  /// choosing which key to use.
  static Future<DeviceIdentity> identify(
    String host,
    int port,
    DeviceIdentity self,
  ) async {
    final connection = await _open(host, port);
    try {
      await connection.sendJson({
        'magic': protocolMagic,
        'v': protocolVersion,
        'id': self.id,
        'name': self.name,
        'nonce': randomToken(),
      });
      final reply = await connection
          .readReply(maxLength: maxHandshakeFrame)
          .timeout(handshakeTimeout);
      if (reply case {'id': final String id, 'name': final String name}) {
        return DeviceIdentity(id: id, name: name);
      }
      throw const ProtocolException('Malformed handshake');
    } finally {
      connection.destroy();
    }
  }

  /// Asks the person at device [expectedId] for access and returns its
  /// endpoint. [onCompare] gets the number that must also appear over there.
  /// Completing [cancelled] gives up.
  static Future<Endpoint> requestPairing({
    required String host,
    required int port,
    required String expectedId,
    required DeviceIdentity self,
    required void Function(String number) onCompare,
    required Future<void> cancelled,
  }) async {
    final connection = await _open(host, port);
    unawaited(cancelled.then((_) => connection.destroy()));
    try {
      final certificate = connection._peerFingerprint;
      final nonce = randomToken();
      await connection.sendJson({
        'magic': protocolMagic,
        'v': protocolVersion,
        'id': self.id,
        'name': self.name,
        'pair': sha256.convert(utf8.encode(nonce)).toString(),
      });
      final challenge = await connection.readReply(
        maxLength: maxHandshakeFrame,
      );
      final serverNonce = challenge['nonce'];
      if (serverNonce is! String || challenge['id'] != expectedId) {
        throw const RemoteException('identity', 'A different device answered');
      }
      await connection.sendJson({'nonce': nonce});
      onCompare(_comparisonNumber(nonce, serverNonce, certificate));
      final reply = await connection.readFrame(
        maxLength: maxHandshakeFrame,
        timeout: approvalTimeout + handshakeTimeout,
      );
      throwIfError(reply.json);
      if (reply.json['key'] case final String key) {
        return Endpoint(host: host, port: port, key: base64Decode(key));
      }
      throw const ProtocolException('Malformed handshake');
    } finally {
      connection.destroy();
    }
  }

  static Future<FrameConnection> _open(String host, int port) async {
    final raw = await Socket.connect(host, port, timeout: connectTimeout);
    return _secure(
      raw,
      () => SecureSocket.secure(
        raw,
        context: SecurityContext(),
        // The handshake authenticates the certificate instead.
        onBadCertificate: (_) => true,
      ),
    );
  }

  String get _peerFingerprint {
    final certificate = socket.peerCertificate;
    if (certificate == null) {
      throw const ProtocolException('Malformed handshake');
    }
    return fingerprint(certificate.der);
  }

  /// Wraps an accepted socket in TLS; [acceptHandshake] must follow.
  static Future<FrameConnection> accept(Socket raw, SecurityContext context) =>
      _secure(raw, () => SecureSocket.secureServer(raw, context));

  static Future<FrameConnection> _secure(
    Socket raw,
    Future<SecureSocket> Function() upgrade,
  ) async {
    try {
      raw.setOption(SocketOption.tcpNoDelay, true);
      return FrameConnection(await upgrade().timeout(handshakeTimeout));
    } on Object {
      raw.destroy();
      rethrow;
    }
  }

  Future<void> _clientHandshake(Uint8List key, DeviceIdentity self) async {
    final certificate = _peerFingerprint;
    final nonce = randomToken();
    await sendJson({
      'magic': protocolMagic,
      'v': protocolVersion,
      'id': self.id,
      'name': self.name,
      'nonce': nonce,
    });
    final challenge = await readReply(maxLength: maxHandshakeFrame);
    if (challenge['v'] != protocolVersion) {
      throw const ProtocolException('Incompatible protocol version');
    }
    final serverNonce = challenge['nonce'];
    if (serverNonce is! String) {
      throw const ProtocolException('Malformed handshake');
    }
    await sendJson({
      'mac': _mac(key, 'client', nonce, serverNonce, certificate),
    });
    final proof = await readReply(maxLength: maxHandshakeFrame);
    final expected = _mac(key, 'server', nonce, serverNonce, certificate);
    if (!_sameMac(expected, proof['mac'])) {
      throw const RemoteException('auth', 'Peer failed authentication');
    }
  }

  /// Authenticates an incoming connection and returns the peer's identity, or
  /// null if this was a pairing request, which ends the connection. [approve]
  /// asks the user; its [gone] future completes if the peer hangs up first.
  Future<DeviceIdentity?> acceptHandshake(
    Uint8List key,
    String certificate,
    DeviceIdentity self, {
    required Future<bool> Function(
      DeviceIdentity peer,
      String number,
      Future<void> gone,
    )
    approve,
  }) async {
    final hello = await _readHandshake();
    if (hello case {
      'magic': protocolMagic,
      'v': final int version,
      'id': final String id,
      'name': final String name,
    }) {
      if (version != protocolVersion) {
        throw const RemoteException('version', 'Incompatible protocol version');
      }
      final peer = DeviceIdentity(id: id, name: name);
      final nonce = randomToken();
      final challenge = {
        'v': protocolVersion,
        'id': self.id,
        'name': self.name,
        'nonce': nonce,
      };
      if (hello case {'nonce': final String clientNonce}) {
        await sendJson(challenge);
        final Map<String, Object?> auth;
        try {
          auth = await _readHandshake();
        } on ProtocolException {
          return null; // Only wanted to know who we are; see [identify].
        }
        final expected = _mac(key, 'client', clientNonce, nonce, certificate);
        if (!_sameMac(expected, auth['mac'])) {
          throw const RemoteException('auth', 'Wrong pairing code');
        }
        await sendJson({
          'mac': _mac(key, 'server', clientNonce, nonce, certificate),
        });
        return peer;
      }
      if (hello case {'pair': final String commitment}) {
        await sendJson(challenge);
        final clientNonce = (await _readHandshake())['nonce'];
        if (clientNonce is! String ||
            sha256.convert(utf8.encode(clientNonce)).toString() != commitment) {
          throw const ProtocolException('Malformed handshake');
        }
        // The peer stays silent while waiting, so any event is a hang-up.
        final gone = _input.moveNext().then((_) {}, onError: (_) {});
        final approved = await approve(
          peer,
          _comparisonNumber(clientNonce, nonce, certificate),
          gone,
        );
        if (!approved) {
          throw const RemoteException('denied', 'The other device declined');
        }
        await sendJson({'key': base64Encode(key)});
        return null;
      }
    }
    throw const ProtocolException('Not a FileTransferPlus client');
  }

  Future<Map<String, Object?>> _readHandshake() async =>
      (await readFrame(maxLength: maxHandshakeFrame).timeout(handshakeTimeout))
          .json;

  Future<void> sendJson(Map<String, Object?> message) =>
      _send(FrameType.json, utf8.encode(jsonEncode(message)));

  Future<void> sendData(Uint8List data) => _send(FrameType.data, data);

  Future<void> _send(FrameType type, List<int> payload) async {
    if (payload.length > maxJsonFrame) {
      throw const RemoteException('too_large', 'Response is too large');
    }
    final header = ByteData(5)
      ..setUint8(0, type.index)
      ..setUint32(1, payload.length);
    try {
      socket
        ..add(header.buffer.asUint8List())
        ..add(payload);
      await socket.flush().timeout(ioTimeout);
    } on StateError {
      // What a TLS socket throws once the peer has closed it.
      throw const ProtocolException('Connection lost');
    }
  }

  /// Reads a frame. An oversized or unknown frame is a protocol error.
  Future<Frame> readFrame({
    int maxLength = maxJsonFrame,
    Duration timeout = ioTimeout,
  }) async {
    final header = ByteData.sublistView(await _read(5, timeout));
    final type = header.getUint8(0);
    final length = header.getUint32(1);
    if (type >= FrameType.values.length || length > maxLength) {
      throw const ProtocolException('Invalid frame');
    }
    return Frame(FrameType.values[type], await _read(length, timeout));
  }

  /// Reads a control frame and throws if it carries an error.
  Future<Map<String, Object?>> readReply({int maxLength = maxJsonFrame}) async {
    final json = (await readFrame(maxLength: maxLength)).json;
    throwIfError(json);
    return json;
  }

  Future<Map<String, Object?>> request(Map<String, Object?> message) async {
    await sendJson(message);
    return readReply();
  }

  static void throwIfError(Map<String, Object?> json) {
    if (json['error'] case final String code) {
      throw RemoteException(code, '${json['message'] ?? code}');
    }
  }

  Future<Uint8List> _read(int count, Duration timeout) async {
    final result = Uint8List(count);
    var filled = 0;
    while (filled < count) {
      if (_offset == _buffer.length) {
        if (!await _input.moveNext().timeout(timeout)) {
          throw const ProtocolException('Connection closed by peer');
        }
        _buffer = _input.current;
        _offset = 0;
      }
      final take = min(count - filled, _buffer.length - _offset);
      result.setRange(filled, filled + take, _buffer, _offset);
      filled += take;
      _offset += take;
    }
    return result;
  }

  void destroy() => socket.destroy();
}
