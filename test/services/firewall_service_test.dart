import 'dart:io';

import 'package:file_transfer_plus/services/firewall_service.dart';
import 'package:flutter_test/flutter_test.dart';

const enabled = '# comment\nENABLED=yes\nLOGLEVEL=low\n';
const openRules =
    '### tuple ### allow udp 45454 0.0.0.0/0 any 0.0.0.0/0 in\n'
    '### tuple ### allow tcp 45455 0.0.0.0/0 any 0.0.0.0/0 in\n';

void main() {
  late List<String> logs;
  late List<String> commands;
  late bool configured;

  setUp(() {
    logs = [];
    commands = [];
    configured = false;
  });

  /// [results] maps the start of a command line to (exit code, output);
  /// anything else is treated as not installed.
  Future<void> run(
    String os, {
    Map<String, String> files = const {},
    Map<String, (int, String)> results = const {},
  }) => FirewallService(
    onLog: (entry) => logs.add(entry.message),
    wasConfigured: () => configured,
    markConfigured: () async => configured = true,
    operatingSystem: os,
    readFile: (path) async =>
        files[path] ?? (throw FileSystemException('denied', path)),
    run: (executable, arguments) async {
      final name = executable.split(r'\').last;
      final line = [name, ...arguments].join(' ');
      commands.add(line);
      for (final MapEntry(:key, :value) in results.entries) {
        if (line.startsWith(key)) {
          return ProcessResult(1, value.$1, value.$2, '');
        }
      }
      throw ProcessException(executable, arguments);
    },
  ).ensureFirewallRules();

  List<String> elevated() => commands
      .where((c) => c.startsWith('pkexec') || c.startsWith('powershell'))
      .toList();

  test('does nothing on Android', () async {
    await run('android');
    expect(logs, isEmpty);
    expect(commands, isEmpty);
  });

  test('reports when no firewall is active', () async {
    await run('linux', files: {'/etc/ufw/ufw.conf': 'ENABLED=no\n'});
    expect(logs, ['Checking firewall...', 'No active firewall detected']);
  });

  test('ufw: leaves open ports alone', () async {
    await run(
      'linux',
      files: {'/etc/ufw/ufw.conf': enabled, '/etc/ufw/user.rules': openRules},
    );
    expect(logs.last, 'Ports already open');
    expect(elevated(), isEmpty);
  });

  test('ufw: opens missing ports with one prompt', () async {
    await run(
      'linux',
      files: {
        '/etc/ufw/ufw.conf': enabled,
        '/etc/ufw/user.rules': openRules
            .split('\n')
            .first
            .replaceFirst('allow', 'deny'),
      },
      results: {'pkexec': (0, '')},
    );
    expect(elevated(), [
      'pkexec sh -c ufw allow 45454/udp && ufw allow 45455/tcp',
    ]);
    expect(logs, [
      'Checking firewall...',
      'Requesting firewall permission...',
      'Firewall ports opened',
    ]);
  });

  test('ufw: asks only once when the rules are unreadable', () async {
    for (var i = 0; i < 2; i++) {
      await run(
        'linux',
        files: {'/etc/ufw/ufw.conf': enabled},
        results: {'pkexec': (0, '')},
      );
    }
    expect(elevated(), hasLength(1));
    expect(logs.last, 'Ports already open');
  });

  for (final code in [126, 127]) {
    test('pkexec exit code $code counts as skipped', () async {
      await run(
        'linux',
        files: {'/etc/ufw/ufw.conf': enabled},
        results: {'pkexec': (code, '')},
      );
      expect(logs.last, startsWith('Firewall setup skipped by user'));
      expect(configured, isFalse);
    });
  }

  test('a missing pkexec is reported', () async {
    await run('linux', files: {'/etc/ufw/ufw.conf': enabled});
    expect(logs.last, contains('pkexec is not installed'));
  });

  test('firewalld: understands port ranges', () async {
    await run(
      'linux',
      results: {
        'systemctl': (0, 'active'),
        'firewall-cmd': (0, '1025-65535/udp 1025-65535/tcp\n'),
      },
    );
    expect(logs.last, 'Ports already open');
  });

  test('firewalld: opens missing ports', () async {
    await run(
      'linux',
      results: {
        'systemctl': (0, 'active'),
        'firewall-cmd': (0, '45454/udp 45455/udp\n'),
        'pkexec': (0, ''),
      },
    );
    expect(elevated().single, contains('--add-port=45455/tcp --permanent'));
  });

  test('Windows: leaves existing rules alone', () async {
    await run(
      'windows',
      results: {'netsh.exe': (0, 'LocalPort: 45454\nLocalPort: 45455')},
    );
    expect(logs.last, 'Ports already open');
    expect(elevated(), isEmpty);
  });

  test('Windows: adds both rules with one prompt', () async {
    await run(
      'windows',
      results: {'netsh.exe': (1, ''), 'powershell.exe': (0, '')},
    );
    expect(elevated().single, contains('protocol=UDP localport=45454'));
    expect(elevated().single, contains('protocol=TCP localport=45455'));
    expect(logs.last, 'Firewall ports opened');
  });

  test('Windows: declining UAC counts as skipped', () async {
    await run(
      'windows',
      results: {'netsh.exe': (1, ''), 'powershell.exe': (126, '')},
    );
    expect(logs.last, startsWith('Firewall setup skipped by user'));
  });
}
