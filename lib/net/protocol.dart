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
    final raw = await Socket.connect(
      endpoint.host,
      endpoint.port,
      timeout: connectTimeout,
    );
    final connection = await _secure(
      raw,
      () => SecureSocket.secure(
        raw,
        context: SecurityContext(),
        // The handshake below authenticates the certificate instead.
        onBadCertificate: (_) => true,
      ),
    );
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
    final peer = socket.peerCertificate;
    if (peer == null) throw const ProtocolException('Malformed handshake');
    final certificate = fingerprint(peer.der);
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

  /// Authenticates an incoming connection and returns the peer's identity.
  Future<DeviceIdentity> acceptHandshake(
    Uint8List key,
    String certificate,
    DeviceIdentity self,
  ) async {
    final hello = (await readFrame(maxLength: maxHandshakeFrame)).json;
    if (hello case {
      'magic': protocolMagic,
      'v': final int version,
      'id': final String id,
      'name': final String name,
      'nonce': final String clientNonce,
    }) {
      if (version != protocolVersion) {
        throw const RemoteException('version', 'Incompatible protocol version');
      }
      final nonce = randomToken();
      await sendJson({
        'v': protocolVersion,
        'id': self.id,
        'name': self.name,
        'nonce': nonce,
      });
      final auth = (await readFrame(maxLength: maxHandshakeFrame)).json;
      final expected = _mac(key, 'client', clientNonce, nonce, certificate);
      if (!_sameMac(expected, auth['mac'])) {
        throw const RemoteException('auth', 'Wrong pairing code');
      }
      await sendJson({
        'mac': _mac(key, 'server', clientNonce, nonce, certificate),
      });
      return DeviceIdentity(id: id, name: name);
    }
    throw const ProtocolException('Not a FileTransferPlus client');
  }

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
    socket
      ..add(header.buffer.asUint8List())
      ..add(payload);
    await socket.flush().timeout(ioTimeout);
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
