import 'dart:convert';
import 'dart:io';

import 'package:file_transfer_plus/net/protocol.dart';
import 'package:file_transfer_plus/services/discovery_service.dart';
import 'package:flutter_test/flutter_test.dart';

/// Covers the UDP layer; mDNS needs the platform's daemon.
void main() {
  DiscoveryService create(
    String id, {
    int tcpPort = 1234,
    List<InternetAddress>? targets,
    void Function(String)? onLog,
  }) => DiscoveryService(
    self: DeviceIdentity(id: id, name: 'Device $id'),
    tcpPort: tcpPort,
    udpPort: 45999,
    interval: const Duration(milliseconds: 100),
    timeout: const Duration(milliseconds: 300),
    useMdns: false,
    broadcastTargets: targets ?? [InternetAddress('127.255.255.255')],
    onLog: (entry) => onLog?.call(entry.message),
  );

  Future<List<DiscoveredDevice>> next(
    DiscoveryService service,
    bool Function(List<DiscoveredDevice>) test,
  ) => service.devices.firstWhere(test).timeout(const Duration(seconds: 5));

  test('devices find each other and expire without heartbeats', () async {
    final a = create('a');
    final b = create('b');
    addTearDown(a.stop);
    await a.start();
    await b.start();
    final found = (await next(a, (d) => d.isNotEmpty)).single;
    expect(found.id, 'b');
    expect(found.name, 'Device b');
    expect(found.platform, Platform.operatingSystem);
    expect(found.port, 1234);
    await next(b, (d) => d.isNotEmpty);
    // Late listeners get the current list immediately.
    expect(await a.devices.first, [found]);

    await b.stop();
    await next(a, (d) => d.isEmpty);
  }, skip: Platform.isLinux ? false : 'needs SO_REUSEPORT broadcast');

  test('a device that is not sharing sees others but stays hidden', () async {
    final hidden = create('hidden', tcpPort: 0);
    final visible = create('visible');
    addTearDown(hidden.stop);
    addTearDown(visible.stop);
    await hidden.start();
    await visible.start();
    await next(hidden, (d) => d.isNotEmpty);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(visible.current, isEmpty);
  }, skip: Platform.isLinux ? false : 'needs SO_REUSEPORT broadcast');

  test('ignores malformed heartbeats', () async {
    final service = create('a');
    addTearDown(service.stop);
    await service.start();
    final socket = await RawDatagramSocket.bind('127.0.0.1', 0);
    addTearDown(socket.close);
    void send(String text) =>
        socket.send(utf8.encode(text), InternetAddress('127.0.0.1'), 45999);
    send('nonsense');
    send('[1]');
    send('{"id":"x","name":"x","os":"linux","port":70000}');
    send('{"id":"x","name":5,"os":"linux","port":1}');
    send('{"id":"ok","name":"ok","os":"windows","port":1}');
    final devices = await next(service, (d) => d.isNotEmpty);
    expect(devices.single.id, 'ok');
  });

  test('an unreachable target does not end discovery', () async {
    final logs = <String>[];
    final a = create(
      'a',
      targets: [InternetAddress('::1'), InternetAddress('127.255.255.255')],
      onLog: logs.add,
    );
    addTearDown(a.stop);
    await a.start();
    await Future<void>.delayed(const Duration(milliseconds: 300));
    final b = create('b');
    addTearDown(b.stop);
    await b.start();
    await next(a, (d) => d.isNotEmpty);
    await next(b, (d) => d.isNotEmpty);
    expect(logs.where((l) => l.startsWith('Cannot announce')), hasLength(1));
  }, skip: Platform.isLinux ? false : 'needs SO_REUSEPORT broadcast');

  test('answers heartbeats directly, but not replies', () async {
    final service = create('a', targets: const []);
    addTearDown(service.stop);
    await service.start();
    final peer = await RawDatagramSocket.bind(
      '127.0.0.2',
      45999,
      reusePort: true,
    );
    addTearDown(peer.close);
    final received = <Object?>[];
    peer.listen((event) {
      final datagram = event == RawSocketEvent.read ? peer.receive() : null;
      if (datagram != null) {
        received.add(jsonDecode(utf8.decode(datagram.data)));
      }
    });
    Future<void> send(String extra) async {
      peer.send(
        utf8.encode('{"id":"p","name":"p","os":"linux","port":1$extra}'),
        InternetAddress('127.0.0.1'),
        45999,
      );
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }

    await send('');
    await send('');
    expect(received, hasLength(2));
    expect(received.first, containsPair('reply', true));
    await send(',"reply":true');
    expect(received, hasLength(2));
  }, skip: Platform.isLinux ? false : 'needs 127.0.0.2');

  test('tells Wi-Fi from mobile data on Android', () {
    expect(
      ['wlan0', 'swlan0', 'ap0'].every(DiscoveryService.isAndroidLan),
      isTrue,
    );
    expect(
      ['rmnet_data0', 'ccmni1', 'tun0'].any(DiscoveryService.isAndroidLan),
      isFalse,
    );
  });
}
