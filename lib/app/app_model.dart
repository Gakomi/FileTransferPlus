import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../net/discovery.dart';
import '../net/log.dart';
import '../net/protocol.dart';
import '../net/remote_path.dart';
import '../net/server.dart';
import '../net/transfers.dart';
import 'file_source.dart';
import 'pane_controller.dart';

class ShareSettings {
  const ShareSettings({
    required this.name,
    required this.code,
    required this.folder,
    required this.enabled,
    required this.readOnly,
  });

  final String name;
  final String code;
  final String folder;
  final bool enabled;
  final bool readOnly;
}

/// Owns the networking services and everything the main window shows.
class AppModel extends ChangeNotifier {
  AppModel({
    required SharedPreferences preferences,
    required this.localStart,
    required String defaultShare,
  }) : _preferences = preferences {
    final id = preferences.getString('id') ?? randomToken();
    final host = Platform.localHostname;
    share = ShareSettings(
      name:
          preferences.getString('name') ??
          (Platform.isAndroid ? 'Android device' : host),
      code: preferences.getString('code') ?? generatePairingCode(),
      folder: preferences.getString('shareFolder') ?? defaultShare,
      enabled: preferences.getBool('shareEnabled') ?? true,
      readOnly: preferences.getBool('shareReadOnly') ?? false,
    );
    unawaited(preferences.setString('id', id));
    unawaited(preferences.setString('code', share.code));
    self = DeviceIdentity(id: id, name: share.name);
    transfers = TransferManager(
      self: self,
      onLog: log,
      onFinished: _transferFinished,
    );
  }

  static const _maxLogEntries = 500;

  static Future<AppModel> load() async {
    final String start;
    final String share;
    if (Platform.isAndroid) {
      // App-specific storage, usable without any permission.
      final directory =
          await getExternalStorageDirectory() ??
          await getApplicationDocumentsDirectory();
      start = directory.path;
      share = p.join(directory.path, 'Shared');
    } else {
      final environment = Platform.environment;
      start =
          environment[Platform.isWindows ? 'USERPROFILE' : 'HOME'] ??
          Directory.current.path;
      final downloads = await getDownloadsDirectory();
      share = p.join(downloads?.path ?? start, 'FileTransferPlus');
    }
    return AppModel(
      preferences: await SharedPreferences.getInstance(),
      localStart: start,
      defaultShare: share,
    );
  }

  final SharedPreferences _preferences;
  final String localStart;
  final PaneController local = PaneController();
  final PaneController remote = PaneController();
  final ValueNotifier<List<LogEntry>> logs = ValueNotifier(const []);
  late final TransferManager transfers;
  late DeviceIdentity self;
  late ShareSettings share;

  DiscoveryService? discovery;
  FileServerHandle? _server;
  RemoteSource? _remoteSource;
  Timer? _refreshTimer;
  final Set<PaneController> _stale = {};
  List<String> addresses = const [];
  bool connecting = false;
  bool _disposed = false;

  Endpoint? get connection => _remoteSource?.endpoint;
  int? get sharePort => _server?.port;
  String get lastHost => _preferences.getString('lastHost') ?? '';
  int get lastPort => _preferences.getInt('lastPort') ?? defaultTcpPort;

  void log(LogEntry entry) {
    if (_disposed) return;
    final entries = logs.value;
    final skip = entries.length >= _maxLogEntries ? 1 : 0;
    logs.value = [...entries.skip(skip), entry];
  }

  Future<void> start() async {
    await Future.wait([
      local.attach(const LocalSource(), localStart),
      _startServices(),
    ]);
    if (Platform.isAndroid) {
      needsStorageAccess = true;
      _changed();
      await checkStorageAccess();
    }
  }

  Future<void> _startServices() async {
    if (share.enabled) {
      try {
        await Directory(share.folder).create(recursive: true);
        _server = await _startServer(defaultTcpPort).onError<ProtocolException>(
          // E.g. a second instance; any free port works with discovery.
          (_, _) => _startServer(0),
        );
      } on Object catch (e) {
        log(LogEntry('Sharing failed: ${describeError(e)}', LogLevel.error));
      }
    }
    try {
      addresses = [
        for (final interface in await NetworkInterface.list(
          type: InternetAddressType.IPv4,
        ))
          for (final address in interface.addresses) address.address,
      ];
      // Port 0 is ignored by peers: we can find them but are not offered.
      final service = DiscoveryService(
        self: self,
        tcpPort: _server?.port ?? 0,
        onLog: log,
      );
      discovery = service;
      await service.start();
    } on Object catch (e) {
      log(LogEntry('Discovery failed: ${describeError(e)}', LogLevel.error));
    }
    _changed();
  }

  Future<FileServerHandle> _startServer(int port) => FileServerHandle.start(
    ServerConfig(
      identity: self,
      code: share.code,
      rootPath: share.folder,
      port: port,
      readOnly: share.readOnly,
    ),
    onLog: log,
  );

  Future<void> _stopServices() async {
    discovery?.dispose();
    discovery = null;
    final server = _server;
    _server = null;
    await server?.stop();
  }

  Future<void> updateShare(ShareSettings settings) async {
    share = settings;
    self = DeviceIdentity(id: self.id, name: settings.name);
    await _preferences.setString('name', settings.name);
    await _preferences.setString('code', settings.code);
    await _preferences.setString('shareFolder', settings.folder);
    await _preferences.setBool('shareEnabled', settings.enabled);
    await _preferences.setBool('shareReadOnly', settings.readOnly);
    await _stopServices();
    _changed();
    await _startServices();
  }

  /// Android only: whether shared storage still needs the user's permission.
  bool needsStorageAccess = false;

  static const _androidStorage = '/storage/emulated/0';

  /// Android 11+ has a separate "all files" switch; older versions, where it
  /// is reported as restricted, use the classic storage permission.
  static Future<Permission> _storagePermission() async =>
      await Permission.manageExternalStorage.status.isRestricted
      ? Permission.storage
      : Permission.manageExternalStorage;

  Future<void> requestStorageAccess() async {
    final permission = await _storagePermission();
    final status = await permission.request();
    if (status.isPermanentlyDenied) await openAppSettings();
    await checkStorageAccess();
  }

  /// Also called on resume, as the permission is granted in system settings.
  Future<void> checkStorageAccess() async {
    if (!Platform.isAndroid) return;
    final granted = await (await _storagePermission()).isGranted;
    if (_disposed || needsStorageAccess == !granted) return;
    needsStorageAccess = !granted;
    _changed();
    if (granted) await _useSharedStorage();
  }

  /// Files in the app's own folder are invisible to other apps, so move to
  /// the regular storage as soon as that is possible.
  Future<void> _useSharedStorage() async {
    log(LogEntry('Storage access granted', LogLevel.success));
    unawaited(local.open(_androidStorage));
    if (_preferences.getString('shareFolder') != null) return;
    await updateShare(
      ShareSettings(
        name: share.name,
        code: share.code,
        folder: p.join(_androidStorage, 'Download', 'FileTransferPlus'),
        enabled: share.enabled,
        readOnly: share.readOnly,
      ),
    );
  }

  Future<void> connect(String host, int port, String code) async {
    if (connecting) return;
    disconnect();
    connecting = true;
    _changed();
    log(LogEntry('Connecting to $host:$port'));
    try {
      final endpoint = await Endpoint.pair(host: host, port: port, code: code);
      final source = await RemoteSource.connect(endpoint, self);
      if (_disposed) return source.close();
      _remoteSource = source;
      log(LogEntry('Connected to $endpoint', LogLevel.success));
      await _preferences.setString('lastHost', endpoint.host);
      await _preferences.setInt('lastPort', endpoint.port);
      unawaited(remote.attach(source, '/'));
    } on Object catch (e) {
      log(LogEntry('Connection failed: ${describeError(e)}', LogLevel.error));
    } finally {
      connecting = false;
      _changed();
    }
  }

  void disconnect() {
    final source = _remoteSource;
    if (source == null) return;
    _remoteSource = null;
    source.close();
    remote.detach();
    log(LogEntry('Disconnected from ${source.endpoint}'));
    _changed();
  }

  PaneController _target(TransferDirection direction) =>
      direction == TransferDirection.upload ? remote : local;

  /// Items whose name already exists in the destination folder.
  List<FileItem> conflicts(TransferDirection direction, List<FileItem> items) {
    final existing = {for (final item in _target(direction).items) item.name};
    return items.where((item) => existing.contains(item.name)).toList();
  }

  /// Queues [items] into the folder currently open in the other pane.
  Future<void> transfer(
    TransferDirection direction,
    List<FileItem> items, {
    bool overwrite = false,
  }) async {
    final endpoint = connection;
    final target = _target(direction);
    final source = target.source;
    if (endpoint == null || source == null) return;
    final folder = target.path;
    final isUpload = direction == TransferDirection.upload;
    for (final item in items) {
      if (!isUpload && !isSafeName(item.name)) {
        log(LogEntry('Skipped ${item.path}: name not allowed', LogLevel.error));
        continue;
      }
      final destination = source.join(folder, item.name);
      if (!item.isDirectory) {
        transfers.enqueue(
          endpoint: endpoint,
          direction: direction,
          localPath: isUpload ? item.path : destination,
          remotePath: isUpload ? destination : item.path,
          overwrite: overwrite,
          size: item.size,
        );
        continue;
      }
      try {
        await (isUpload
            ? transfers.enqueueUploadFolder(
                endpoint: endpoint,
                localDir: item.path,
                remoteDir: destination,
                overwrite: overwrite,
              )
            : transfers.enqueueDownloadFolder(
                endpoint: endpoint,
                remoteDir: item.path,
                localDir: destination,
                overwrite: overwrite,
              ));
      } on Object catch (e) {
        log(
          LogEntry(
            'Could not queue all of ${item.path}: ${describeError(e)}',
            LogLevel.error,
          ),
        );
      }
      _scheduleRefresh(target);
    }
  }

  void _transferFinished(TransferTask task) {
    if (task.status == TransferStatus.completed) {
      _scheduleRefresh(_target(task.direction));
    }
  }

  /// Batches refreshes so a burst of small files causes only a few.
  void _scheduleRefresh(PaneController pane) {
    if (_disposed) return;
    _stale.add(pane);
    _refreshTimer ??= Timer(const Duration(milliseconds: 500), () {
      _refreshTimer = null;
      for (final pane in _stale.toList()) {
        // Wait for navigation in progress instead of superseding it.
        if (pane.loading) {
          _scheduleRefresh(pane);
        } else {
          _stale.remove(pane);
          unawaited(pane.refresh());
        }
      }
    });
  }

  void _changed() {
    if (!_disposed) notifyListeners();
  }

  /// Stops everything, removing the temporary files of unfinished transfers.
  Future<void> shutdown() async {
    _disposed = true;
    _refreshTimer?.cancel();
    _remoteSource?.close();
    await transfers.cancelAll().timeout(
      const Duration(seconds: 5),
      onTimeout: () {},
    );
    transfers.dispose();
    await _stopServices();
    local.dispose();
    remote.dispose();
    logs.dispose();
    super.dispose();
  }
}
