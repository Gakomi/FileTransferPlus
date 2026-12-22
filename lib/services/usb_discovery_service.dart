import 'dart:async';
import 'dart:io';

import '../net/log.dart';
import '../net/protocol.dart';
import 'discovery_service.dart';
import 'firewall_service.dart' show CommandRunner;

/// Where the Android SDK usually keeps adb.
List<String> sdkAdbPaths(
  Map<String, String> environment, {
  required bool windows,
}) {
  final slash = windows ? r'\' : '/';
  final base = environment[windows ? 'LOCALAPPDATA' : 'HOME'];
  return [
    for (final sdk in [
      environment['ANDROID_HOME'],
      environment['ANDROID_SDK_ROOT'],
      if (base != null) [base, 'Android', 'Sdk'].join(slash),
    ])
      if (sdk != null && sdk.isNotEmpty)
        [sdk, 'platform-tools', windows ? 'adb.exe' : 'adb'].join(slash),
  ];
}

/// Finds Android phones on a USB cable and tunnels a local port to the app on
/// each of them with `adb forward`. Linux and Windows only.
class UsbDiscoveryService {
  UsbDiscoveryService({
    this.interval = const Duration(seconds: 2),
    this.onLog,
    CommandRunner? run,
    String? operatingSystem,
    Map<String, String>? environment,
  }) : _run = run ?? Process.run,
       _os = operatingSystem ?? Platform.operatingSystem,
       _environment = environment ?? Platform.environment;

  static const firstLocalPort = 45456;
  static const _portAttempts = 50;
  static const _timeout = Duration(seconds: 10);

  /// How long to wait before looking for a missing adb again.
  static const _missingInterval = Duration(seconds: 30);

  final Duration interval;
  final LogSink? onLog;
  final CommandRunner _run;
  final String _os;
  final Map<String, String> _environment;

  final _changes = StreamController<List<DiscoveredDevice>>.broadcast();
  List<DiscoveredDevice> _current = const [];

  /// Local port by serial. Kept after unplugging, so that a transfer resumes
  /// when the same phone comes back.
  final Map<String, int> _ports = {};

  /// Last problem logged per serial, to report each only once.
  final Map<String, String> _hints = {};
  String? _adb;
  String? _preferred;
  bool _reportedMissing = false;
  bool _stopped = false;
  Timer? _timer;
  Future<void>? _polling;

  Stream<List<DiscoveredDevice>> get devices => _changes.stream;
  List<DiscoveredDevice> get current => _current;

  /// Uses [adb] if given, and otherwise looks for it.
  void start({String? adb}) {
    if (_stopped) return;
    _adb = _preferred = adb;
    if (_os == 'linux' || _os == 'windows') _polling = _poll();
  }

  /// Stops polling and removes the tunnels.
  Future<void> stop() async {
    if (_stopped) return;
    _stopped = true;
    _timer?.cancel();
    await _polling;
    for (final device in _current) {
      await _command([
        '-s',
        _serial(device),
        'forward',
        '--remove',
        'tcp:${device.port}',
      ]);
    }
    unawaited(_changes.close());
  }

  static const _idPrefix = 'usb:';
  static String _serial(DiscoveredDevice device) =>
      device.id.substring(_idPrefix.length);

  void _log(String message, [LogLevel level = LogLevel.info]) =>
      onLog?.call(LogEntry(message, level));

  Future<void> _poll() async {
    var next = interval;
    try {
      final result = await _command(['devices', '-l']);
      if (result == null) {
        // adb is missing or hangs.
        if (_adb == null) next = _missingInterval;
        await _update(const {});
      } else if (result.exitCode == 0) {
        await _update(_parse('${result.stdout}'));
      }
    } on Object catch (e) {
      _log('USB detection error: $e', LogLevel.error);
    }
    if (!_stopped) _timer = Timer(next, () => _polling = _poll());
  }

  /// Runs adb; null if it is not installed or does not answer.
  Future<ProcessResult?> _command(List<String> arguments) async {
    for (final adb in _adb == null ? _candidates() : [_adb!]) {
      try {
        final result = await _run(adb, arguments).timeout(_timeout);
        if (_adb == null) _log('USB detection active');
        _adb = adb;
        _reportedMissing = false;
        return result;
      } on ProcessException {
        _adb = null;
      } on TimeoutException {
        return null;
      }
    }
    if (!_reportedMissing) {
      _reportedMissing = true;
      _log('USB detection off: adb (Android platform-tools) is not installed');
    }
    return null;
  }

  List<String> _candidates() => [
    ?_preferred,
    'adb',
    ...sdkAdbPaths(_environment, windows: _os == 'windows'),
  ];

  /// Model by serial of the usable phones; logs why others are not.
  Map<String, String> _parse(String output) {
    final phones = <String, String>{};
    final seen = <String>{};
    for (final line in output.split('\n')) {
      final match = RegExp(
        r'^(\S+)\s+(device|unauthorized|offline|no permissions)\b(.*)',
      ).firstMatch(line);
      if (match == null) continue;
      final serial = match[1]!;
      // Emulators and wireless debugging are not cables.
      if (serial.startsWith('emulator-') ||
          serial.contains(':') ||
          serial.contains('._adb-tls-connect')) {
        continue;
      }
      seen.add(serial);
      final hint = switch (match[2]!) {
        'unauthorized' =>
          'USB phone found: unlock it and tap "Allow" under '
              '"Allow USB debugging?"',
        'no permissions' =>
          'USB phone found, but this user may not access it: install the '
              'Android udev rules, then plug it in again',
        _ => null,
      };
      if (hint != null && _hints[serial] != hint) {
        _hints[serial] = hint;
        _log(hint, LogLevel.error);
      }
      if (match[2] != 'device') continue;
      _hints.remove(serial);
      final model = RegExp(r'\bmodel:(\S+)').firstMatch(match[3]!)?[1];
      phones[serial] = model?.replaceAll('_', ' ') ?? 'Android phone';
    }
    _hints.removeWhere((serial, _) => !seen.contains(serial));
    return phones;
  }

  Future<void> _update(Map<String, String> phones) async {
    final tunnels = phones.isEmpty ? <(String, int)>{} : await _tunnels();
    if (tunnels == null) return;
    final next = <DiscoveredDevice>[];
    for (final MapEntry(key: serial, value: model) in phones.entries) {
      final port = await _ensureTunnel(serial, tunnels);
      if (port == null) continue;
      next.add(
        DiscoveredDevice(
          id: '$_idPrefix$serial',
          name: model,
          platform: 'android',
          addresses: const ['127.0.0.1'],
          port: port,
          connectionType: ConnectionType.usb,
        ),
      );
    }
    for (final device in _current) {
      if (next.any((other) => other.id == device.id)) continue;
      _log('${device.name} was unplugged');
      // adb usually drops the tunnel itself; then this has no effect.
      await _command([
        '-s',
        _serial(device),
        'forward',
        '--remove',
        'tcp:${device.port}',
      ]);
    }
    for (final device in next) {
      if (_current.any((other) => other.id == device.id)) continue;
      _log('Found ${device.name} on USB', LogLevel.success);
    }
    final changed =
        next.length != _current.length || !next.every(_current.contains);
    _current = List.unmodifiable(next);
    if (changed && !_stopped) _changes.add(_current);
  }

  /// Existing tunnels to our port, as (serial, local port). Asking adb each
  /// time notices tunnels lost to a quick replug or an adb restart, and finds
  /// those left by a crash.
  Future<Set<(String, int)>?> _tunnels() async {
    final result = await _command(['forward', '--list']);
    if (result == null || result.exitCode != 0) return null;
    return {
      for (final match in RegExp(
        '^(\\S+) tcp:(\\d+) tcp:$defaultTcpPort\\s*\$',
        multiLine: true,
      ).allMatches('${result.stdout}'))
        (match[1]!, int.parse(match[2]!)),
    };
  }

  /// Returns the local port tunnelled to [serial], creating it if needed.
  Future<int?> _ensureTunnel(String serial, Set<(String, int)> tunnels) async {
    final known = _ports[serial];
    if (known != null && tunnels.contains((serial, known))) return known;
    if (known == null) {
      for (final (owner, port) in tunnels) {
        if (owner == serial) return _ports[serial] = port;
      }
    }
    final taken = {..._ports.values, for (final (_, port) in tunnels) port};
    String? problem;
    for (final port in [
      ?known,
      for (var i = 0; i < _portAttempts; i++)
        if (!taken.contains(firstLocalPort + i)) firstLocalPort + i,
    ]) {
      // --no-rebind: never take over a port that another tool forwards.
      final result = await _command([
        '-s',
        serial,
        'forward',
        '--no-rebind',
        'tcp:$port',
        'tcp:$defaultTcpPort',
      ]);
      if (result == null) return null;
      if (result.exitCode == 0) {
        _hints.remove(serial);
        return _ports[serial] = port;
      }
      problem = '${result.stderr}'.trim();
      // Any other failure concerns the phone, not the port.
      if (!problem.contains('bind')) break;
    }
    final hint = 'USB tunnel failed: $problem';
    if (_hints[serial] != hint) {
      _hints[serial] = hint;
      _log(hint, LogLevel.error);
    }
    return null;
  }
}
