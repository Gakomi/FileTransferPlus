import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'log.dart';
import 'protocol.dart';

class Peer {
  const Peer({
    required this.id,
    required this.name,
    required this.platform,
    required this.address,
    required this.port,
    required this.lastSeen,
  });

  final String id;
  final String name;
  final String platform;
  final String address;

  /// TCP port of the peer's file server.
  final int port;
  final DateTime lastSeen;
}

/// Announces this device over UDP broadcast and tracks announcing peers.
/// Announcements are unauthenticated hints; pairing happens over TCP.
class DiscoveryService extends ChangeNotifier {
  DiscoveryService({
    required this.self,
    required this.tcpPort,
    this.port = defaultDiscoveryPort,
    this.interval = const Duration(seconds: 2),
    this.targets,
    this.onLog,
  });

  static const _maxPeers = 256;

  final DeviceIdentity self;
  final int tcpPort;
  final int port;
  final Duration interval;

  /// Overrides the broadcast addresses, for tests.
  final List<InternetAddress>? targets;
  final LogSink? onLog;

  final Map<String, Peer> _peers = {};
  RawDatagramSocket? _socket;
  Timer? _timer;

  List<Peer> get peers =>
      _peers.values.toList()..sort((a, b) => a.name.compareTo(b.name));

  Future<void> start() async {
    if (_socket != null) return;
    final socket = await RawDatagramSocket.bind(
      InternetAddress.anyIPv4,
      port,
      reuseAddress: true,
      reusePort: Platform.isLinux,
    );
    socket.broadcastEnabled = true;
    _socket = socket;
    socket.listen(
      (event) {
        if (event != RawSocketEvent.read) return;
        final datagram = socket.receive();
        if (datagram != null) _receive(datagram);
      },
      // E.g. Windows reports ICMP "port unreachable" here; not fatal.
      onError: (Object _) {},
    );
    onLog?.call(LogEntry('Discovery listening on UDP port $port'));
    _timer = Timer.periodic(interval, (_) => _tick());
    _tick();
  }

  void stop() {
    _timer?.cancel();
    _timer = null;
    final socket = _socket;
    _socket = null;
    if (socket == null) return;
    for (final target in targets ?? [InternetAddress('255.255.255.255')]) {
      _send(socket, 'bye', target);
    }
    socket.close();
    _peers.clear();
  }

  @override
  void dispose() {
    stop();
    super.dispose();
  }

  Future<void> _tick() async {
    final cutoff = DateTime.now().subtract(interval * 4);
    final before = _peers.length;
    _peers.removeWhere((_, peer) => peer.lastSeen.isBefore(cutoff));
    if (_peers.length != before) notifyListeners();

    final addresses = targets ?? await _broadcastAddresses();
    final socket = _socket;
    if (socket == null) return;
    for (final address in addresses) {
      _send(socket, 'announce', address);
    }
  }

  /// The limited broadcast only leaves through one interface on most systems,
  /// so each interface's subnet is addressed too. Dart does not expose
  /// netmasks; /24 is assumed, which covers typical home and office LANs.
  static Future<List<InternetAddress>> _broadcastAddresses() async {
    final result = {'255.255.255.255'};
    try {
      final interfaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
      );
      for (final address in interfaces.expand((i) => i.addresses)) {
        final bytes = address.rawAddress;
        result.add('${bytes[0]}.${bytes[1]}.${bytes[2]}.255');
      }
    } on SocketException {
      // Fall back to the limited broadcast.
    }
    return result.map(InternetAddress.new).toList();
  }

  void _send(RawDatagramSocket socket, String type, InternetAddress address) {
    final message = utf8.encode(
      jsonEncode({
        'magic': protocolMagic,
        'v': protocolVersion,
        'type': type,
        'id': self.id,
        'name': self.name,
        'platform': Platform.operatingSystem,
        'port': tcpPort,
      }),
    );
    try {
      socket.send(message, address, port);
    } on SocketException {
      // Interface down or unreachable; retried on the next tick.
    }
  }

  void _receive(Datagram datagram) {
    if (datagram.data.length > 2048) return;
    final Object? json;
    try {
      json = jsonDecode(utf8.decode(datagram.data));
    } on FormatException {
      return;
    }
    if (json
        case {
          'magic': protocolMagic,
          'v': protocolVersion,
          'type': final String type,
          'id': final String id,
          'name': final String name,
          'platform': final String platform,
          'port': final int tcpPort,
        }
        when id != self.id && tcpPort > 0 && tcpPort < 65536) {
      final known = _peers[id];
      if (type == 'bye') {
        if (known?.address == datagram.address.address) {
          _peers.remove(id);
          notifyListeners();
        }
        return;
      }
      if (known == null && _peers.length >= _maxPeers) return;
      final peer = Peer(
        id: id,
        name: name.length > 64 ? name.substring(0, 64) : name,
        platform: platform,
        address: datagram.address.address,
        port: tcpPort,
        lastSeen: DateTime.now(),
      );
      _peers[id] = peer;
      if (known == null) {
        onLog?.call(LogEntry('Discovered ${peer.name} (${peer.address})'));
        // Answer directly in case our broadcasts don't reach this peer.
        final socket = _socket;
        if (socket != null) _send(socket, 'reply', datagram.address);
      }
      if (known == null ||
          known.name != peer.name ||
          known.address != peer.address ||
          known.port != peer.port) {
        notifyListeners();
      }
    }
  }
}
