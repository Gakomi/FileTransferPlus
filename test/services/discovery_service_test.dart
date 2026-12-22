import 'dart:convert';
import 'dart:io';

import 'package:file_transfer_plus/net/protocol.dart';
import 'package:file_transfer_plus/services/discovery_service.dart';
import 'package:flutter_test/flutter_test.dart';

/// Covers the UDP layer; mDNS needs the platform's daemon.
void main() {
  DiscoveryService create(String id, {int tcpPort = 1234}) => DiscoveryService(
    self: DeviceIdentity(id: id, name: 'Device $id'),
    tcpPort: tcpPort,
    udpPort: 45999,
    interval: const Duration(milliseconds: 100),
    timeout: const Duration(milliseconds: 300),
    useMdns: false,
    broadcastTargets: [InternetAddress('127.255.255.255')],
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
}
