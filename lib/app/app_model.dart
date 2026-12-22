import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../net/log.dart';
import '../net/protocol.dart';
import '../net/remote_path.dart';
import '../net/server.dart';
import '../net/transfers.dart';
import '../services/discovery_service.dart';
import '../services/firewall_service.dart';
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
    String? defaultName,
  }) : _preferences = preferences {
    final id = preferences.getString('id') ?? randomToken();
    share = ShareSettings(
      name:
          preferences.getString('name') ??
          defaultName ??
          Platform.localHostname,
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
  static const _platform = MethodChannel('filetransferplus/platform');

  static Future<AppModel> load() async {
    String? name;
    final String start;
    final String share;
    if (Platform.isAndroid) {
      try {
        name = await _platform.invokeMethod<String>('deviceName');
      } on Exception {
        // Use the fallback below.
      }
      name ??= 'Android device';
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
      defaultName: name,
    );
  }

  final SharedPreferences _preferences;
  final String localStart;
  final PaneController local = PaneController();
  final PaneController remote = PaneController();
  final ValueNotifier<List<LogEntry>> logs = ValueNotifier(const []);
  late final TransferManager transfers;
  late final firewall = FirewallService(
    onLog: log,
    wasConfigured: () => _preferences.getBool('firewallConfigured') ?? false,
    markConfigured: () => _preferences.setBool('firewallConfigured', true),
  );
  late DeviceIdentity self;
  late ShareSettings share;

  DiscoveryService? discovery;
  FileServerHandle? _server;
  RemoteSource? _remoteSource;
  Timer? _refreshTimer;
  final Set<PaneController> _stale = {};
  List<String> addresses = const [];
  bool connecting = false;

  /// Nearby device being connected to, or connected.
  DiscoveredDevice? device;

  /// Number to compare while the other device decides about us.
  String? comparisonNumber;

  /// A device asking this one for access.
  final ValueNotifier<PairingRequest?> pairingRequest = ValueNotifier(null);
  Completer<void>? _cancelConnect;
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

  /// Shows local files at once, and goes online after [networkReady].
  Future<void> start({Future<void>? networkReady}) async {
    await Future.wait([
      local.attach(const LocalSource(), localStart),
      Future.value(networkReady).then((_) => _startServices()),
    ]);
    if (Platform.isAndroid) {
      needsStorageAccess = true;
      _changed();
      await checkStorageAccess();
    }
  }

  Future<void> _startServices() async {
    if (_disposed) return;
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
    onPairing: (request) {
      if (!_disposed) pairingRequest.value = request;
    },
  );

  Future<void> _stopServices() async {
    final service = discovery;
    discovery = null;
    await service?.stop();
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

  /// Connects with a pairing code, for devices that discovery cannot see.
  Future<void> connect(String host, int port, String code) => _connect(
    '$host:$port',
    () async {
      final endpoint = await Endpoint.pair(host: host, port: port, code: code);
      final source = await RemoteSource.connect(endpoint, self);
      await _preferences.setString('lastHost', host);
      await _preferences.setInt('lastPort', port);
      return source;
    },
  );

  /// One-click connection. The first time, the other device has to agree;
  /// its key is then remembered until it creates a new pairing code.
  Future<void> connectTo(DiscoveredDevice target) => _connect(
    target.name,
    device: target,
    () async {
      final setting = 'key.${target.id}';
      final saved = _preferences.getString(setting);
      if (saved != null) {
        try {
          return await _tryAddresses(
            target,
            (host) => RemoteSource.connect(
              Endpoint(host: host, port: target.port, key: base64Decode(saved)),
              self,
            ),
          );
        } on RemoteException catch (e) {
          if (e.code != 'auth') rethrow;
          log(LogEntry('${target.name} has a new code; asking again'));
          await _preferences.remove(setting);
        }
      }
      final endpoint = await _tryAddresses(
        target,
        (host) => FrameConnection.requestPairing(
          host: host,
          port: target.port,
          expectedId: target.id,
          self: self,
          cancelled: _cancelConnect!.future,
          onCompare: (number) {
            comparisonNumber = number;
            _changed();
          },
        ),
      );
      comparisonNumber = null;
      final source = await RemoteSource.connect(endpoint, self);
      await _preferences.setString(setting, base64Encode(endpoint.key));
      return source;
    },
  );

  /// Tries the next address only while the device could not be reached.
  Future<T> _tryAddresses<T>(
    DiscoveredDevice target,
    Future<T> Function(String host) action,
  ) async {
    for (final host in target.addresses) {
      try {
        return await action(host);
      } on Object catch (e) {
        final last = host == target.addresses.last;
        final asked = comparisonNumber != null;
        if (last || asked || !isTransientError(e)) rethrow;
      }
      if (_cancelConnect?.isCompleted ?? true) break;
    }
    throw const RemoteException('cancelled', 'Cancelled');
  }

  Future<void> _connect(
    String label,
    Future<RemoteSource> Function() open, {
    DiscoveredDevice? device,
  }) async {
    if (connecting) return;
    disconnect();
    final cancel = _cancelConnect = Completer<void>();
    connecting = true;
    this.device = device;
    _changed();
    log(LogEntry('Connecting to $label'));
    try {
      final source = await open();
      if (cancel.isCompleted) {
        source.close();
        throw const RemoteException('cancelled', 'Cancelled');
      }
      _remoteSource = source;
      log(LogEntry('Connected to $label', LogLevel.success));
      unawaited(remote.attach(source, '/'));
    } on Object catch (e) {
      this.device = null;
      log(
        cancel.isCompleted
            ? LogEntry('Connection to $label cancelled')
            : LogEntry(
                'Connection to $label failed: ${describeError(e)}',
                LogLevel.error,
              ),
      );
    } finally {
      connecting = false;
      comparisonNumber = null;
      _changed();
    }
  }

  void cancelConnect() {
    final cancel = _cancelConnect;
    if (connecting && cancel != null && !cancel.isCompleted) cancel.complete();
  }

  void disconnect() {
    final source = _remoteSource;
    if (source == null) return;
    _remoteSource = null;
    device = null;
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
    cancelConnect();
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
    pairingRequest.dispose();
    super.dispose();
  }
}
