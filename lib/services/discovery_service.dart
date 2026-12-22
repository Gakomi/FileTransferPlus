import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bonsoir/bonsoir.dart';
import 'package:flutter/foundation.dart';

import '../net/log.dart';
import '../net/protocol.dart';

enum ConnectionType { wifi, usb }

/// A device on this network, or on a USB cable, that accepts connections.
@immutable
class DiscoveredDevice {
  const DiscoveredDevice({
    required this.id,
    required this.name,
    required this.platform,
    required this.addresses,
    required this.port,
    this.connectionType = ConnectionType.wifi,
  });

  final String id;
  final String name;

  /// 'windows', 'linux', 'android', ...
  final String platform;

  /// IPv4 addresses, most reliable first.
  final List<String> addresses;
  final int port;
  final ConnectionType connectionType;

  String get host => addresses.first;

  @override
  bool operator ==(Object other) =>
      other is DiscoveredDevice &&
      other.id == id &&
      other.name == name &&
      other.platform == platform &&
      other.port == port &&
      other.connectionType == connectionType &&
      listEquals(other.addresses, addresses);

  @override
  int get hashCode => Object.hash(id, name, platform, port, connectionType);
}

/// Finds devices through mDNS and, for networks that filter multicast, UDP
/// broadcast heartbeats. Both layers run at once and are merged by device id.
/// Announcements are unauthenticated hints; pairing happens over TCP.
class DiscoveryService {
  DiscoveryService({
    required this.self,
    required this.tcpPort,
    this.udpPort = defaultDiscoveryPort,
    this.interval = const Duration(milliseconds: 1500),
    this.timeout = const Duration(seconds: 6),
    this.useMdns = true,
    this.useUdp = true,
    this.broadcastTargets,
    this.onLog,
  });

  static const serviceType = '_ftpplus._tcp';
  static const _maxDevices = 256;

  final DeviceIdentity self;

  /// Port to advertise. 0 only looks for others.
  final int tcpPort;
  final int udpPort;
  final Duration interval;

  /// How long a device stays listed without a heartbeat.
  final Duration timeout;
  final bool useMdns;
  final bool useUdp;

  /// Overrides the broadcast addresses, for tests.
  final List<InternetAddress>? broadcastTargets;
  final LogSink? onLog;

  final _changes = StreamController<List<DiscoveredDevice>>.broadcast();

  /// Devices by id, with the time of their last heartbeat.
  final Map<String, (DiscoveredDevice, DateTime)> _heartbeats = {};

  /// Devices by mDNS service name. mDNS sends no heartbeats; the system
  /// reports when a service disappears or its record expires.
  final Map<String, DiscoveredDevice> _services = {};

  List<DiscoveredDevice> _current = const [];
  RawDatagramSocket? _socket;

  /// Targets that the last heartbeat could not be sent to.
  final Set<String> _unreachable = {};

  /// Addresses already logged, to report each only once.
  final Set<String> _peers = {};
  String _loggedTargets = '';
  Timer? _timer;
  BonsoirBroadcast? _advertiser;
  BonsoirDiscovery? _browser;
  bool _stopped = false;

  /// Live device list; every listener first receives the current one.
  late final Stream<List<DiscoveredDevice>> devices = Stream.multi((listener) {
    listener.add(_current);
    if (_changes.isClosed) {
      listener.close();
      return;
    }
    final subscription = _changes.stream.listen(
      listener.add,
      onDone: listener.close,
    );
    listener.onCancel = subscription.cancel;
  });

  List<DiscoveredDevice> get current => _current;

  /// Starts both layers. One failing never affects the other.
  Future<void> start() => Future.wait([
    if (useMdns)
      _guard('mDNS', () => _startMdns().timeout(const Duration(seconds: 10))),
    if (useUdp) _guard('UDP', _startUdp),
  ]);

  Future<void> stop() async {
    if (_stopped) return;
    _stopped = true;
    _timer?.cancel();
    _socket?.close();
    await _changes.close();
    for (final stop in [_advertiser?.stop, _browser?.stop]) {
      try {
        await stop?.call().timeout(const Duration(seconds: 2));
      } on Object {
        // Never started or already gone.
      }
    }
  }

  Future<void> _guard(String layer, Future<void> Function() start) async {
    try {
      await start();
      if (!_stopped) onLog?.call(LogEntry('$layer discovery active'));
    } on Object catch (e) {
      final reason = e.toString().split('\n').first;
      onLog?.call(
        LogEntry('$layer discovery unavailable: $reason', LogLevel.error),
      );
    }
  }

  // --- mDNS ---

  Future<void> _startMdns() async {
    final browser = BonsoirDiscovery(type: serviceType, printLogs: false);
    await browser.initialize();
    if (_stopped) return;
    _browser = browser;
    browser.eventStream!.listen((event) {
      switch (event) {
        case BonsoirDiscoveryServiceFoundEvent(:final service):
          unawaited(
            Future(() => browser.serviceResolver.resolveService(service))
                .catchError((Object _) {}),
          );
        case BonsoirDiscoveryServiceResolvedEvent(:final service) ||
            BonsoirDiscoveryServiceUpdatedEvent(:final service):
          _addService(service);
        case BonsoirDiscoveryServiceLostEvent(:final service):
          _services.remove(service.name);
          _publish();
        default:
          break;
      }
    }, onError: (Object _) {});
    await browser.start();
    if (tcpPort == 0 || _stopped) return;

    final advertiser = BonsoirBroadcast(
      printLogs: false,
      service: BonsoirService(
        name: _serviceName(self),
        type: serviceType,
        port: tcpPort,
        attributes: {
          'id': self.id,
          'deviceName': self.name,
          'platform': Platform.operatingSystem,
          'tcpPort': '$tcpPort',
        },
      ),
    );
    await advertiser.initialize();
    if (_stopped) return;
    _advertiser = advertiser;
    await advertiser.start();
  }

  /// Service names must be unique on the network, so part of the id is added;
  /// the UI shows the TXT record's name. DNS labels hold at most 63 bytes.
  static String _serviceName(DeviceIdentity device) {
    var name = device.name.replaceAll(RegExp(r'[\x00-\x1f\x7f]'), '');
    while (utf8.encode(name).length > 50) {
      name = String.fromCharCodes(name.runes.toList()..removeLast());
    }
    final id = device.id;
    return '$name (${id.length > 8 ? id.substring(0, 8) : id})';
  }

  void _addService(BonsoirService service) {
    final attributes = service.attributes;
    final device = _device(
      id: attributes['id'],
      name: attributes['deviceName'],
      platform: attributes['platform'],
      port: int.tryParse(attributes['tcpPort'] ?? ''),
      addresses: [
        for (final address in service.hostAddresses)
          if (InternetAddress.tryParse(address)?.type ==
              InternetAddressType.IPv4)
            address,
      ],
    );
    if (device == null || device.addresses.isEmpty) return;
    if (_services.length >= _maxDevices &&
        !_services.containsKey(service.name)) {
      return;
    }
    _services[service.name] = device;
    _publish();
  }

  // --- UDP ---

  Future<void> _startUdp() async {
    await _listen();
    if (_stopped) return;
    _timer = Timer.periodic(interval, (_) => _tick());
    await _tick();
  }

  Future<void> _listen() async {
    final socket = await RawDatagramSocket.bind(
      InternetAddress.anyIPv4,
      udpPort,
      reuseAddress: true,
      reusePort: Platform.isLinux,
    );
    if (_stopped) return socket.close();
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
      // Dart closes a socket after any error; the next tick opens a new one.
      onDone: () {
        if (identical(_socket, socket)) _socket = null;
      },
    );
  }

  Future<void> _tick() async {
    final cutoff = DateTime.now().subtract(timeout);
    _heartbeats.removeWhere((_, entry) => entry.$2.isBefore(cutoff));
    _publish();
    if (_socket == null) {
      try {
        await _listen();
      } on SocketException {
        // The next tick tries again.
      }
    }
    if (tcpPort == 0) return;
    final targets = broadcastTargets ?? await _broadcastAddresses();
    if (_stopped) return;
    final label = targets.map((target) => target.address).join(', ');
    if (label != _loggedTargets) {
      _loggedTargets = label;
      onLog?.call(LogEntry('Announcing to $label'));
    }
    await Future.wait(targets.map(_sendHeartbeat));
  }

  /// The limited broadcast only leaves through one interface on most systems,
  /// so each interface's subnet is addressed too. Dart does not expose
  /// netmasks; /24 is assumed, which covers typical home and office LANs.
  static Future<List<InternetAddress>> _broadcastAddresses() async {
    final result = <String>{};
    try {
      for (final interface in await NetworkInterface.list(
        type: InternetAddressType.IPv4,
      )) {
        for (final address in interface.addresses) {
          if (!isLan(interface.name, address.address)) continue;
          final bytes = address.rawAddress;
          result.add('${bytes[0]}.${bytes[1]}.${bytes[2]}.255');
        }
      }
    } on SocketException {
      // Fall back to the limited broadcast.
    }
    return [...result, '255.255.255.255'].map(InternetAddress.new).toList();
  }

  /// Whether an interface leads to a real network, as opposed to containers,
  /// virtual machines, VPNs or mobile data.
  @visibleForTesting
  static bool isLan(String name, String address) =>
      !address.startsWith(RegExp(r'127\.|172\.1[78]\.')) &&
      !RegExp(
        r'^(lo$|docker|br-|veth|virbr|vmnet|vboxnet|tun|tap|wg|tailscale|zt'
        r'|rmnet|ccmni|dummy)|vEthernet|VirtualBox|VMware',
      ).hasMatch(name);

  /// Sends from a socket of its own: Dart closes a socket when a send fails,
  /// so one unreachable target would otherwise end discovery for good.
  Future<void> _sendHeartbeat(
    InternetAddress target, {
    bool reply = false,
  }) async {
    final message = jsonEncode({
      'id': self.id,
      'name': self.name,
      'os': Platform.operatingSystem,
      'port': tcpPort,
      // Replies are not answered, or two devices would never stop.
      if (reply) 'reply': true,
    });
    RawDatagramSocket? socket;
    Object? error;
    try {
      socket = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
      socket
        ..listen((_) {}, onError: (Object e) => error = e)
        ..broadcastEnabled = true
        ..send(utf8.encode(message), target, udpPort);
      // A failed send is reported to the listener shortly afterwards.
      await Future<void>.delayed(Duration.zero);
    } on Object catch (e) {
      error = e;
    } finally {
      socket?.close();
    }
    if (_stopped) return;
    if (error == null) {
      _unreachable.remove(target.address);
    } else if (_unreachable.add(target.address)) {
      final reason = switch (error) {
        SocketException(:final osError?) => osError.message,
        _ => '$error',
      };
      onLog?.call(LogEntry('Cannot announce to ${target.address}: $reason'));
    }
  }

  void _receive(Datagram datagram) {
    if (_stopped || datagram.data.length > 2048) return;
    final Object? json;
    try {
      json = jsonDecode(utf8.decode(datagram.data));
    } on FormatException {
      return;
    }
    if (json is! Map) return;
    final address = datagram.address.address;
    // Version 0.1.0 announced itself differently and cannot be paired with.
    if (json case {'magic': protocolMagic, 'name': final String name}) {
      if (_peers.length < _maxDevices && _peers.add(address)) {
        final label = name.replaceAll(RegExp(r'[\x00-\x1f\x7f]'), '');
        onLog?.call(
          LogEntry(
            '${String.fromCharCodes(label.runes.take(64))} ($address) runs '
            'FileTransferPlus 0.1.0, which is too old. Update it there; on '
            'Android, uninstall the old version first.',
            LogLevel.error,
          ),
        );
      }
      return;
    }
    final device = _device(
      id: json['id'],
      name: json['name'],
      platform: json['os'],
      port: json['port'],
      addresses: [address],
    );
    if (device == null) return;
    if (_peers.length < _maxDevices && _peers.add(address)) {
      onLog?.call(LogEntry('Received an announcement from $address'));
    }
    final isNew = !_heartbeats.containsKey(device.id);
    if (isNew && _heartbeats.length >= _maxDevices) return;
    _heartbeats[device.id] = (device, DateTime.now());
    // Answer directly in case our broadcasts don't reach this device.
    if (tcpPort != 0 && json['reply'] != true) {
      unawaited(_sendHeartbeat(datagram.address, reply: true));
    }
    _publish();
  }

  // --- Merging ---

  /// Validates an announcement; null if malformed or our own.
  DiscoveredDevice? _device({
    required Object? id,
    required Object? name,
    required Object? platform,
    required Object? port,
    required List<String> addresses,
  }) {
    if (id is! String || id.isEmpty || id.length > 64 || id == self.id) {
      return null;
    }
    if (name is! String || platform is! String) return null;
    if (port is! int || port < 1 || port > 65535) return null;
    final label = name.replaceAll(RegExp(r'[\x00-\x1f\x7f]'), '').trim();
    return DiscoveredDevice(
      id: id,
      name: label.isEmpty
          ? addresses.firstOrNull ?? id
          : String.fromCharCodes(label.runes.take(64)),
      platform: platform,
      addresses: addresses,
      port: port,
    );
  }

  void _publish() {
    if (_stopped) return;
    final merged = {for (final device in _services.values) device.id: device};
    for (final (device, _) in _heartbeats.values) {
      // The sender address of a heartbeat is known to be reachable, unlike
      // mDNS records, which can include virtual interfaces.
      merged[device.id] = DiscoveredDevice(
        id: device.id,
        name: device.name,
        platform: device.platform,
        port: device.port,
        addresses: {
          ...device.addresses,
          ...?merged[device.id]?.addresses,
        }.toList(),
      );
    }
    final next = merged.values.toList()
      ..sort((a, b) {
        final byName = a.name.toLowerCase().compareTo(b.name.toLowerCase());
        return byName != 0 ? byName : a.id.compareTo(b.id);
      });
    if (listEquals(next, _current)) return;
    final known = {for (final device in _current) device.id};
    final present = {for (final device in next) device.id};
    for (final device in next) {
      if (!known.contains(device.id)) {
        onLog?.call(
          LogEntry('Found ${device.name} (${device.addresses.first})'),
        );
      }
    }
    for (final device in _current) {
      if (!present.contains(device.id)) {
        onLog?.call(LogEntry('${device.name} is no longer nearby'));
      }
    }
    _current = List.unmodifiable(next);
    _changes.add(_current);
  }
}
