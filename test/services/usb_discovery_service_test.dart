import 'dart:io';

import 'package:file_transfer_plus/services/discovery_service.dart';
import 'package:file_transfer_plus/services/usb_discovery_service.dart';
import 'package:flutter_test/flutter_test.dart';

/// Imitates the parts of adb that the service uses.
class FakeAdb {
  bool installed = true;
  String executable = 'adb';

  /// Lines of `adb devices -l`, by serial.
  final Map<String, String> devices = {};

  /// Local port -> (serial, remote).
  final Map<int, (String, String)> forwards = {};
  final Set<int> busyPorts = {};
  final List<String> calls = [];

  void plug(String serial, [String details = 'device usb:1-2 model:Pixel_9']) =>
      devices[serial] = details;

  Future<ProcessResult> run(String command, List<String> arguments) async {
    if (!installed || command != executable) {
      throw ProcessException(command, arguments);
    }
    calls.add(arguments.join(' '));
    ProcessResult result(int code, [String out = '', String error = '']) =>
        ProcessResult(1, code, out, error);
    switch (arguments) {
      case ['devices', '-l']:
        final lines = devices.entries.map((e) => '${e.key}  ${e.value}');
        return result(
          0,
          '* daemon started successfully\n'
          'List of devices attached\n${lines.join('\r\n')}\r\n\n',
        );
      case ['forward', '--list']:
        final lines = forwards.entries.map(
          (e) => '${e.value.$1} tcp:${e.key} ${e.value.$2}\r\n',
        );
        return result(0, lines.join());
      case ['-s', final serial, 'forward', '--no-rebind', final from, final to]:
        final port = int.parse(from.substring(4));
        if (busyPorts.contains(port) || forwards.containsKey(port)) {
          return result(1, '', 'adb: error: cannot bind listener');
        }
        forwards[port] = (serial, to);
        return result(0);
      case ['-s', _, 'forward', '--remove', final from]:
        final removed = forwards.remove(int.parse(from.substring(4)));
        return result(removed == null ? 1 : 0);
    }
    throw UnimplementedError('$arguments');
  }
}

void main() {
  late FakeAdb adb;
  late List<String> logs;
  late UsbDiscoveryService service;

  UsbDiscoveryService create([String os = 'linux']) => UsbDiscoveryService(
    interval: const Duration(milliseconds: 10),
    onLog: (entry) => logs.add(entry.message),
    run: adb.run,
    operatingSystem: os,
    environment: const {'HOME': '/home/me'},
  );

  setUp(() {
    adb = FakeAdb();
    logs = [];
    service = create();
  });
  tearDown(() => service.stop());

  Future<void> polls() =>
      Future<void>.delayed(const Duration(milliseconds: 80));

  test('lists a plugged-in phone and cleans up when unplugged', () async {
    adb.plug('A1');
    service.start();
    await polls();
    final device = service.current.single;
    expect(device.name, 'Pixel 9');
    expect(device.host, '127.0.0.1');
    expect(device.port, 45456);
    expect(device.connectionType, ConnectionType.usb);
    expect(adb.forwards, {45456: ('A1', 'tcp:45455')});

    adb.devices.remove('A1');
    await service.devices.firstWhere((d) => d.isEmpty);
    expect(adb.forwards, isEmpty);

    adb.plug('A1');
    await polls();
    expect(service.current.single.port, 45456);
  });

  test('gives each phone its own port, avoiding ports in use', () async {
    adb
      ..plug('A1')
      ..plug('B2')
      ..busyPorts.add(45456)
      ..forwards[45457] = ('A1', 'tcp:8080');
    service.start();
    await polls();
    expect(service.current.map((d) => d.port), [45458, 45459]);
    expect(adb.forwards[45457], ('A1', 'tcp:8080'));
  });

  test('restores a lost tunnel and reuses a leftover one', () async {
    adb
      ..plug('A1')
      ..forwards[45460] = ('A1', 'tcp:45455');
    service.start();
    await polls();
    expect(service.current.single.port, 45460);
    expect(adb.forwards, hasLength(1));
    adb.forwards.clear();
    await polls();
    expect(adb.forwards, {45460: ('A1', 'tcp:45455')});
  });

  test('explains an unauthorized phone once and ignores non-USB', () async {
    adb
      ..plug('A1', 'unauthorized usb:1-2 transport_id:1')
      ..plug('B2', 'offline')
      ..plug('emulator-5554', 'device model:sdk')
      ..plug('192.168.1.5:5555', 'device model:X');
    service.start();
    await polls();
    expect(service.current, isEmpty);
    expect(logs.where((l) => l.contains('Allow USB debugging')), hasLength(1));

    adb.plug('A1');
    await polls();
    expect(service.current.single.name, 'Pixel 9');
  });

  test('copes with adb missing', () async {
    adb.installed = false;
    service.start();
    await polls();
    expect(service.current, isEmpty);
    expect(logs.single, contains('not installed'));
  });

  test('finds adb in the default SDK folder', () async {
    adb
      ..executable = '/home/me/Android/Sdk/platform-tools/adb'
      ..plug('A1');
    service.start();
    await polls();
    expect(service.current, hasLength(1));
  });

  test('stopping removes the tunnels', () async {
    adb.plug('A1');
    service.start();
    await polls();
    await service.stop();
    expect(adb.forwards, isEmpty);
  });

  test('does nothing on Android', () async {
    final phone = create('android')..start();
    await polls();
    expect(adb.calls, isEmpty);
    await phone.stop();
  });
}
