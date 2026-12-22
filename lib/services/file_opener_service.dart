import 'dart:async';
import 'dart:io';

import 'package:open_filex/open_filex.dart';
import 'package:path/path.dart' as p;

import '../net/protocol.dart';

typedef LaunchRunner = Future<ProcessResult> Function(
  String executable,
  List<String> arguments, {
  Map<String, String>? environment,
});

/// Opens files with the system's default app.
class FileOpenerService {
  FileOpenerService({LaunchRunner? run, String? operatingSystem})
    : _run = run ?? Process.run,
      _os = operatingSystem ?? Platform.operatingSystem;

  final LaunchRunner _run;
  final String _os;

  static const _programs = {
    '.appimage', '.apk', '.appref-ms', '.bat', '.chm', '.cmd', '.com', //
    '.cpl', '.desktop', '.exe', '.gadget', '.hta', '.inf', '.jar', '.js', //
    '.jse', '.lnk', '.msc', '.msi', '.msix', '.msp', '.pif', '.ps1', '.py', //
    '.reg', '.run', '.scr', '.settingcontent-ms', '.sh', '.url', '.vb', //
    '.vbe', '.vbs', '.wsf', '.wsh',
  };

  /// Whether opening a file with this name could run it as a program.
  static bool isProgram(String name) =>
      _programs.contains(p.extension(name).toLowerCase());

  /// Throws if there is no app for [path] or it cannot be started.
  Future<void> open(String path) => switch (_os) {
    'android' => _openAndroid(path),
    'windows' => _openWindows(path),
    _ => _openLinux(path),
  };

  Future<void> _openAndroid(String path) async {
    final result = await OpenFilex.open(path);
    switch (result.type) {
      case ResultType.done:
        return;
      case ResultType.noAppToOpen:
        throw const RemoteException('open', 'no app can open this file');
      default:
        throw RemoteException('open', result.message);
    }
  }

  Future<void> _openLinux(String path) async {
    // Without output pipes, as the opened app would inherit them and could
    // fail once this app closes.
    final code = await _launch('sh', [
      '-c',
      r'exec xdg-open "$1" >/dev/null 2>&1',
      'sh',
      path,
    ]);
    if (code == 0) return;
    throw RemoteException('open', switch (code) {
      2 => 'the file does not exist',
      3 => 'no app can open this file',
      127 => 'xdg-open is not installed',
      _ => 'xdg-open failed (exit code $code)',
    });
  }

  Future<void> _openWindows(String path) async {
    final system = Platform.environment['SystemRoot'] ?? r'C:\Windows';
    // The path is passed outside the command line: `cmd /c start` would run
    // parts of names such as "a&b.txt" as commands.
    final code = await _launch(
      '$system\\System32\\WindowsPowerShell\\v1.0\\powershell.exe',
      [
        '-NoProfile',
        '-NonInteractive',
        '-Command',
        r'Invoke-Item -LiteralPath $env:FTPLUS_OPEN -ErrorAction Stop',
      ],
      environment: {'FTPLUS_OPEN': path},
    );
    if (code != 0) {
      throw const RemoteException('open', 'no app can open this file');
    }
  }

  /// Returns the exit code, or 0 if the launcher stays open with the app.
  Future<int> _launch(
    String executable,
    List<String> arguments, {
    Map<String, String>? environment,
  }) async {
    try {
      final result = await _run(
        executable,
        arguments,
        environment: environment,
      ).timeout(const Duration(seconds: 10));
      return result.exitCode;
    } on TimeoutException {
      return 0;
    }
  }
}

/// Temporary copies of remote files that were opened.
class PreviewCache {
  PreviewCache(this._temporaryDirectory);

  static const _prefix = 'ftp_preview_';
  static const _maxAge = Duration(days: 1);

  final Future<Directory> Function() _temporaryDirectory;

  /// Returns a path for a new copy of [name]. Each gets a private folder of its
  /// own, so that files of the same name never replace each other, not even
  /// while one is open.
  Future<String> newPath(String name) async {
    final folder = await (await _temporaryDirectory()).createTemp(_prefix);
    return p.join(folder.path, name);
  }

  /// Deletes copies left from more than a day ago.
  Future<void> clean() async {
    try {
      final limit = DateTime.now().subtract(_maxAge);
      final entities = (await _temporaryDirectory()).list(followLinks: false);
      await for (final entity in entities) {
        if (entity is! Directory ||
            !p.basename(entity.path).startsWith(_prefix) ||
            (await entity.stat()).modified.isAfter(limit)) {
          continue;
        }
        try {
          await entity.delete(recursive: true);
        } on FileSystemException {
          // Still open, or another user's.
        }
      }
    } on FileSystemException {
      // Tried again at the next start.
    }
  }
}
