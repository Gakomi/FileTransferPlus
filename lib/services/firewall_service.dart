import 'dart:async';
import 'dart:io';

import '../net/log.dart';
import '../net/protocol.dart';

typedef CommandRunner = Future<ProcessResult> Function(
  String executable,
  List<String> arguments,
);

/// Opens the discovery and transfer ports in the system firewall, asking for
/// administrator rights only if something is missing.
class FirewallService {
  FirewallService({
    required this.onLog,
    required this.wasConfigured,
    required this.markConfigured,
    CommandRunner? run,
    Future<String> Function(String path)? readFile,
    String? operatingSystem,
  }) : _run = run ?? Process.run,
       _readFile = readFile ?? ((path) => File(path).readAsString()),
       _os = operatingSystem ?? Platform.operatingSystem;

  static const _udp = defaultDiscoveryPort;
  static const _tcp = defaultTcpPort;
  static const _ruleName = 'FileTransferPlus';
  static const _checkTimeout = Duration(seconds: 10);

  final LogSink onLog;

  /// Whether an earlier run added the ufw rules. Some distributions let only
  /// root read them, and without this every start would ask for a password.
  final bool Function() wasConfigured;
  final Future<void> Function() markConfigured;
  final CommandRunner _run;
  final Future<String> Function(String path) _readFile;
  final String _os;

  /// Never throws; every outcome is logged.
  Future<void> ensureFirewallRules() async {
    if (_os != 'linux' && _os != 'windows') return;
    _log('Checking firewall...');
    try {
      await (_os == 'linux' ? _ensureLinux() : _ensureWindows());
    } on Object catch (e) {
      _log('Firewall setup failed: $e', LogLevel.error);
    }
  }

  void _log(String message, [LogLevel level = LogLevel.info]) =>
      onLog(LogEntry(message, level));

  /// Runs a check that needs no privileges; null if it is unavailable.
  Future<ProcessResult?> _check(String command, List<String> arguments) async {
    try {
      return await _run(command, arguments).timeout(_checkTimeout);
    } on ProcessException {
      return null;
    } on TimeoutException {
      return null;
    }
  }

  void _report(ProcessResult result) {
    switch (result.exitCode) {
      case 0:
        _log('Firewall ports opened', LogLevel.success);
      case 126 || 127:
        _log('Firewall setup skipped by user (USB transfer still available)');
      default:
        final detail = '${result.stderr}'.trim();
        _log(
          'Firewall setup failed (exit code ${result.exitCode})'
          '${detail.isEmpty ? '' : ': $detail'}',
          LogLevel.error,
        );
    }
  }

  // --- Linux ---

  Future<void> _ensureLinux() async {
    final ufw = await _ufwEnabled();
    final firewalld =
        (await _check('systemctl', ['is-active', 'firewalld']))?.exitCode == 0;
    if (!ufw && !firewalld) return _log('No active firewall detected');

    final ufwMissing = ufw && !await _ufwAllows();
    final commands = [
      if (ufwMissing) 'ufw allow $_udp/udp && ufw allow $_tcp/tcp',
      if (firewalld && !await _firewalldAllows())
        'firewall-cmd --add-port=$_udp/udp --add-port=$_tcp/tcp --permanent'
            ' && firewall-cmd --reload',
    ];
    if (commands.isEmpty) return _log('Ports already open');

    _log('Requesting firewall permission...');
    final ProcessResult result;
    try {
      result = await _run('pkexec', ['sh', '-c', commands.join(' && ')]);
    } on ProcessException {
      return _log(
        'pkexec is not installed; run as root: ${commands.join(' && ')}',
        LogLevel.error,
      );
    }
    if (result.exitCode == 0 && ufwMissing) await markConfigured();
    _report(result);
  }

  Future<bool> _ufwEnabled() async {
    try {
      final config = await _readFile('/etc/ufw/ufw.conf');
      return RegExp(
        r'^\s*ENABLED\s*=\s*"?yes',
        multiLine: true,
        caseSensitive: false,
      ).hasMatch(config);
    } on FileSystemException {
      return false;
    }
  }

  /// `ufw status` needs root, so this reads the rules it stores, such as
  /// `### tuple ### allow udp 45454 0.0.0.0/0 any 0.0.0.0/0 in`.
  Future<bool> _ufwAllows() async {
    final String rules;
    try {
      rules = await _readFile('/etc/ufw/user.rules');
    } on FileSystemException {
      return wasConfigured();
    }
    bool allows(int port, String protocol) => RegExp(
      '^### tuple ### allow (?:$protocol|any) $port .* in\\b',
      multiLine: true,
    ).hasMatch(rules);
    return allows(_udp, 'udp') && allows(_tcp, 'tcp');
  }

  Future<bool> _firewalldAllows() async {
    final result = await _check('firewall-cmd', ['--list-ports']);
    if (result == null || result.exitCode != 0) return false;
    // Entries are "45454/udp" or ranges; Fedora opens "1025-65535/udp".
    final entries = RegExp(r'(\d+)(?:-(\d+))?/(\w+)')
        .allMatches('${result.stdout}');
    bool allows(int port, String protocol) => entries.any((entry) {
      final first = int.parse(entry[1]!);
      final last = int.parse(entry[2] ?? entry[1]!);
      return entry[3] == protocol && first <= port && port <= last;
    });
    return allows(_udp, 'udp') && allows(_tcp, 'tcp');
  }

  // --- Windows ---

  Future<void> _ensureWindows() async {
    // Full paths, so that no program lying next to the app gets elevated.
    final system =
        '${Platform.environment['SystemRoot'] ?? r'C:\Windows'}'
        r'\System32';
    final existing = await _check('$system\\netsh.exe', [
      'advfirewall',
      'firewall',
      'show',
      'rule',
      'name=$_ruleName',
    ]);
    if (existing != null &&
        existing.exitCode == 0 &&
        '${existing.stdout}'.contains('$_udp') &&
        '${existing.stdout}'.contains('$_tcp')) {
      return _log('Ports already open');
    }

    _log('Requesting firewall permission...');
    String add(String protocol, int port) =>
        'netsh advfirewall firewall add rule name=$_ruleName dir=in'
        ' action=allow protocol=$protocol localport=$port';
    // One elevated process, so UAC asks once. Deleting first prevents
    // duplicates if only one of the rules was left.
    final commands =
        'netsh advfirewall firewall delete rule name=$_ruleName'
        ' & ${add('UDP', _udp)} && ${add('TCP', _tcp)}';
    final result = await _run(
      '$system\\WindowsPowerShell\\v1.0\\powershell.exe',
      [
        '-NoProfile',
        '-Command',
        // Start-Process throws if the user declines.
        "try { \$p = Start-Process '$system\\cmd.exe'"
            " -ArgumentList '/c $commands' -Verb RunAs -WindowStyle Hidden"
            ' -Wait -PassThru -ErrorAction Stop; exit \$p.ExitCode }'
            ' catch { exit 126 }',
      ],
    );
    _report(result);
  }
}
