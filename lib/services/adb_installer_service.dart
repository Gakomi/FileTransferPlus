import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:archive/archive_io.dart';
import 'package:path/path.dart' as p;

import '../net/log.dart';
import 'firewall_service.dart' show CommandRunner;
import 'usb_discovery_service.dart';

/// Finds adb, or installs Google's platform-tools into the app's own folder.
/// Linux and Windows only.
class AdbInstallerService {
  AdbInstallerService({
    required this.supportDirectory,
    this.onLog,
    this.source,
    CommandRunner? run,
    String? operatingSystem,
    Map<String, String>? environment,
  }) : _run = run ?? Process.run,
       _os = operatingSystem ?? Platform.operatingSystem,
       _environment = environment ?? Platform.environment;

  static const _repository = 'https://dl.google.com/android/repository';
  static const _downloadTimeout = Duration(minutes: 10);

  final Directory supportDirectory;
  final LogSink? onLog;

  /// Overrides the download address, for tests.
  final Uri? source;
  final CommandRunner _run;
  final String _os;
  final Map<String, String> _environment;

  bool get _windows => _os == 'windows';
  String get _executable => _windows ? 'adb.exe' : 'adb';

  /// Returns the path of adb, or null if there is none. Never throws.
  Future<String?> ensureAdb() async {
    if (_os != 'linux' && !_windows) return null;
    try {
      final existing = await _find();
      if (existing != null) {
        _log('Using $existing. USB detection active.');
        return existing;
      }
      _log('ADB not found. Downloading Android platform-tools...');
      final installed = await _install();
      _log('ADB installed. USB detection active.', LogLevel.success);
      return installed;
    } on Object catch (e) {
      final reason = switch (e) {
        SocketException() => 'no connection to the download server',
        TimeoutException() => 'the download took too long',
        _ => '$e',
      };
      _log(
        'ADB could not be installed: $reason. '
        'Trying again at the next start.',
        LogLevel.error,
      );
      return null;
    }
  }

  void _log(String message, [LogLevel level = LogLevel.info]) =>
      onLog?.call(LogEntry(message, level));

  String get _installed =>
      p.join(supportDirectory.path, 'platform-tools', _executable);

  Future<String?> _find() async {
    final path = _environment['PATH'] ?? '';
    for (final candidate in [
      _installed,
      // Like `which` and `where`, but without looking in the current folder.
      for (final folder in path.split(_windows ? ';' : ':'))
        if (p.isAbsolute(folder)) p.join(folder, _executable),
      ...sdkAdbPaths(_environment, windows: _windows),
    ]) {
      if (await File(candidate).exists()) return candidate;
    }
    return null;
  }

  Future<String> _install() async {
    final work = Directory(p.join(supportDirectory.path, 'platform-tools.tmp'));
    // Left over if the app was closed during an earlier download.
    if (await work.exists()) await work.delete(recursive: true);
    await work.create(recursive: true);
    try {
      final zip = File(p.join(work.path, 'platform-tools.zip'));
      await _download(zip).timeout(_downloadTimeout);
      await _extract(zip.path, work.path);
      final unpacked = Directory(p.join(work.path, 'platform-tools'));
      final adb = p.join(unpacked.path, _executable);
      if (!_windows) await _run('chmod', ['+x', adb]);
      final check = await _run(adb, ['version']);
      if (check.exitCode != 0) throw const FormatException('adb does not run');
      // Moved into place last, so that a partial copy is never used.
      final target = Directory(p.dirname(_installed));
      if (await target.exists()) await target.delete(recursive: true);
      await unpacked.rename(target.path);
      return _installed;
    } finally {
      try {
        await work.delete(recursive: true);
      } on FileSystemException {
        // Removed before the next download.
      }
    }
  }

  /// Static, so that the isolate does not capture this object.
  static Future<void> _extract(String zip, String folder) =>
      Isolate.run(() => extractFileToDisk(zip, folder));

  Future<void> _download(File target) async {
    final url =
        source ?? Uri.parse('$_repository/platform-tools-latest-$_os.zip');
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 15)
      ..idleTimeout = Duration.zero;
    try {
      final response = await (await client.getUrl(url)).close();
      if (response.statusCode != HttpStatus.ok) {
        throw HttpException('server answered ${response.statusCode}');
      }
      await response
          .timeout(const Duration(seconds: 30))
          .pipe(target.openWrite());
    } finally {
      client.close(force: true);
    }
  }
}
