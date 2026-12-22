import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../net/list_folder.dart';
import '../net/log.dart';
import '../net/protocol.dart';
import '../net/remote_path.dart';
import '../net/server.dart';
import '../net/transfers.dart';
import '../services/adb_installer_service.dart';
import '../services/discovery_service.dart';
import '../services/file_opener_service.dart';
import '../services/firewall_service.dart';
import '../services/usb_discovery_service.dart';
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

/// Files copied in one of the panes, to be pasted in either.
class FileClipboard {
  const FileClipboard(this.source, this.items);

  final FileSource source;
  final List<FileItem> items;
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
    final preferences = await SharedPreferences.getInstance();
    String? name;
    final String start;
    final List<String> oldShares;
    if (Platform.isAndroid) {
      try {
        name = await _platform.invokeMethod<String>('deviceName');
      } on Exception {
        // Use the fallback below.
      }
      name ??= 'Android device';
      start = '/';
      oldShares = [p.join(androidStorage, 'Download', 'FileTransferPlus')];
    } else {
      final environment = Platform.environment;
      start =
          environment[Platform.isWindows ? 'USERPROFILE' : 'HOME'] ??
          Directory.current.path;
      final downloads = await getDownloadsDirectory();
      oldShares = [p.join(downloads?.path ?? start, 'FileTransferPlus')];
    }
    await dropOldShare(preferences, oldShares);
    return AppModel(
      preferences: preferences,
      localStart: start,
      defaultShare: everything,
      defaultName: name,
    );
  }

  /// Earlier versions shared a folder in Downloads and could save that default
  /// as if it had been chosen. Forgets it once, so that choosing the same
  /// folder afterwards is respected.
  @visibleForTesting
  static Future<void> dropOldShare(
    SharedPreferences preferences,
    List<String> oldShares,
  ) async {
    if (preferences.getBool('sharesRoot') ?? false) return;
    if (oldShares.contains(preferences.getString('shareFolder'))) {
      await preferences.remove('shareFolder');
    }
    await preferences.setBool('sharesRoot', true);
  }

  final SharedPreferences _preferences;
  final String localStart;
  late final PaneController local = PaneController(onLog: log);
  late final PaneController remote = PaneController(onLog: log);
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
  late UsbDiscoveryService usb = UsbDiscoveryService(onLog: log);
  StreamSubscription<void>? _wifiChanges;
  StreamSubscription<void>? _usbChanges;
  final _nearbyChanges = StreamController<List<DiscoveredDevice>>.broadcast();

  /// Devices on USB cables, then those on the network. A phone reachable both
  /// ways is listed twice, so that the faster cable can be chosen.
  List<DiscoveredDevice> get nearby => [...usb.current, ...?discovery?.current];
  Stream<List<DiscoveredDevice>> get nearbyChanges => _nearbyChanges.stream;

  void _publishNearby() {
    if (!_disposed) _nearbyChanges.add(nearby);
  }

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
  FileClipboard? clipboard;

  FileOpenerService opener = FileOpenerService();
  PreviewCache previews = PreviewCache(getTemporaryDirectory);

  /// Downloads to open when done, with the remote file.
  final Map<TransferTask, FileItem> _opening = {};

  /// Copies already downloaded from the connected device, by remote path.
  final Map<String, String> _previewed = {};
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
    _usbChanges = usb.devices.listen((_) => _publishNearby());
    unawaited(_startUsb());
    unawaited(previews.clean());
    await Future.wait([
      local.attach(const LocalSource(), localStart),
      Future.value(networkReady).then((_) => _startServices()),
    ]);
    if (Platform.isAndroid) {
      needsStorageAccess = true;
      _changed();
      // One after the other, as only one system dialog can be open.
      await _requestNearbyDevices();
      await checkStorageAccess();
      if (needsStorageAccess) await requestStorageAccess();
    }
  }

  /// Needs adb, which is downloaded the first time.
  Future<void> _startUsb() async {
    if (!Platform.isLinux && !Platform.isWindows) return;
    final installer = AdbInstallerService(
      supportDirectory: await getApplicationSupportDirectory(),
      onLog: log,
    );
    final adb = await installer.ensureAdb();
    if (!_disposed) usb.start(adb: adb);
  }

  /// Android 13+; older versions report it as granted.
  Future<void> _requestNearbyDevices() async {
    try {
      final status = await Permission.nearbyWifiDevices.request();
      if (!status.isGranted) {
        log(LogEntry('Nearby devices permission: ${status.name}'));
      }
    } on Exception catch (e) {
      log(LogEntry('Nearby devices permission: $e', LogLevel.error));
    }
  }

  Future<void> _startServices() async {
    if (_disposed) return;
    if (share.enabled) {
      try {
        if (share.folder != everything) {
          await Directory(share.folder).create(recursive: true);
        }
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
      _wifiChanges = service.devices.listen((_) => _publishNearby());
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
    await _wifiChanges?.cancel();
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
    if (granted) {
      log(LogEntry('Storage access granted', LogLevel.success));
      await local.refresh();
    }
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
      final id = target.connectionType == ConnectionType.usb
          ? await _usbAppId(target)
          : target.id;
      final setting = 'key.$id';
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
          expectedId: id,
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

  /// A cable only reveals the phone's serial number. Asking the app for its id
  /// lets a phone that was already allowed over Wi-Fi skip a new approval.
  Future<String> _usbAppId(DiscoveredDevice target) async {
    try {
      return (await FrameConnection.identify(
        target.host,
        target.port,
        self,
      )).id;
    } on Object catch (e) {
      if (!isTransientError(e)) rethrow;
      throw const RemoteException(
        'not_running',
        'open FileTransferPlus on the phone and turn on sharing there',
      );
    }
  }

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
    if (identical(clipboard?.source, source)) clipboard = null;
    _previewed.clear();
    device = null;
    source.close();
    remote.detach();
    log(LogEntry('Disconnected from ${source.endpoint}'));
    _changed();
  }

  /// Places to jump to in a pane, by label.
  Map<String, String> shortcuts(PaneController pane) => {
    if (identical(pane, remote)) ...{
      '/': '/',
      if (device?.platform == 'android') androidStorage: androidStorage,
      if (device?.platform == 'linux') '/home': '/home',
    } else ...{
      Platform.isWindows ? 'Drives' : '/': '/',
      if (Platform.isAndroid)
        androidStorage: androidStorage
      else
        'Home': localStart,
    },
  };

  PaneController _target(TransferDirection direction) =>
      direction == TransferDirection.upload ? remote : local;

  /// Items whose name already exists in [folder], by default the one open in
  /// the destination pane.
  Future<List<FileItem>> conflicts(
    TransferDirection direction,
    List<FileItem> items, {
    String? folder,
  }) async {
    final target = _target(direction);
    var present = target.items;
    if (folder != null && folder != target.path) {
      try {
        present = await target.source?.list(folder) ?? const [];
      } on Object {
        // The transfer itself will report what is wrong.
        present = const [];
      }
    }
    final existing = {for (final item in present) item.name};
    return items.where((item) => existing.contains(item.name)).toList();
  }

  void copyToClipboard(PaneController pane, List<FileItem> items) {
    final source = pane.source;
    if (source == null || items.isEmpty) return;
    clipboard = FileClipboard(source, items);
    log(LogEntry('Copied ${_names(items)}'));
    _changed();
  }

  static String _names(List<FileItem> items) =>
      items.length == 1 ? items.single.path : '${items.length} items';

  /// Copies [items] of [pane] into [folder] on the same device. Existing files
  /// stay; the copies get another name.
  Future<String?> duplicate(
    PaneController pane,
    List<FileItem> items,
    String folder,
  ) => _change(pane, 'Copying ${_names(items)} to $folder', (source) async {
    final taken = {
      for (final item in await source.list(folder)) item.name.toLowerCase(),
    };
    for (final item in items) {
      final name = freeName(item.name, taken, isDirectory: item.isDirectory);
      taken.add(name.toLowerCase());
      await source.copy(item.path, source.join(folder, name));
    }
  });

  /// "a.txt", "a (copy).txt", "a (copy 2).txt", ...
  @visibleForTesting
  static String freeName(
    String name,
    Set<String> taken, {
    required bool isDirectory,
  }) {
    final dot = isDirectory ? -1 : name.lastIndexOf('.');
    final stem = dot > 0 ? name.substring(0, dot) : name;
    final extension = dot > 0 ? name.substring(dot) : '';
    var result = name;
    for (var i = 1; taken.contains(result.toLowerCase()); i++) {
      result = '$stem (copy${i == 1 ? '' : ' $i'})$extension';
    }
    return result;
  }

  Future<String?> rename(PaneController pane, FileItem item, String name) =>
      _change(pane, 'Renaming ${item.path} to $name', (source) {
        return source.rename(
          item.path,
          source.join(source.parent(item.path), name),
        );
      });

  Future<String?> delete(PaneController pane, List<FileItem> items) =>
      _change(pane, 'Deleting ${_names(items)}', (source) async {
        for (final item in items) {
          await source.delete(item.path);
        }
      });

  /// Changes files in [pane] and refreshes it. Returns what went wrong.
  Future<String?> _change(
    PaneController pane,
    String description,
    Future<void> Function(FileSource source) action,
  ) async {
    final source = pane.source;
    if (source == null) return null;
    log(LogEntry(description));
    try {
      await action(source);
      log(LogEntry('$description: done', LogLevel.success));
      return null;
    } on Object catch (e) {
      final error = '$description failed: ${describeError(e)}';
      log(LogEntry(error, LogLevel.error));
      return error;
    } finally {
      _scheduleRefresh(pane);
    }
  }

  /// Queues [items] into [folder], by default the one open in the other pane.
  Future<void> transfer(
    TransferDirection direction,
    List<FileItem> items, {
    String? folder,
    bool overwrite = false,
  }) async {
    final endpoint = connection;
    final target = _target(direction);
    final source = target.source;
    if (endpoint == null || source == null) return;
    final into = folder ?? target.path;
    final isUpload = direction == TransferDirection.upload;
    for (final item in items) {
      if (!isUpload && !isSafeName(item.name)) {
        log(LogEntry('Skipped ${item.path}: name not allowed', LogLevel.error));
        continue;
      }
      final destination = source.join(into, item.name);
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

  /// Opens a file with the system's default app; a remote one is downloaded to
  /// a temporary folder first.
  Future<void> openFile(PaneController pane, FileItem item) async {
    if (identical(pane, local)) return _open(item.path);
    final endpoint = connection;
    if (endpoint == null) return;
    if (_opening.entries.any(
      (e) => e.value.path == item.path && !e.key.isFinished,
    )) {
      return;
    }
    if (!isSafeName(item.name)) {
      log(
        LogEntry('Cannot open ${item.path}: name not allowed', LogLevel.error),
      );
      return;
    }
    try {
      final previous = _previewed[item.path];
      if (previous != null && await _isCopyOf(previous, item)) {
        return await _open(previous);
      }
      final path = await previews.newPath(item.name);
      final task = transfers.enqueue(
        endpoint: endpoint,
        direction: TransferDirection.download,
        localPath: path,
        remotePath: item.path,
        size: item.size,
      );
      _opening[task] = item;
    } on Object catch (e) {
      log(
        LogEntry(
          'Cannot open ${item.path}: ${describeError(e)}',
          LogLevel.error,
        ),
      );
    }
  }

  /// Whether neither the copy nor the original changed since the download.
  /// File systems keep times with different precision.
  static Future<bool> _isCopyOf(String path, FileItem item) async {
    final stat = await FileStat.stat(path);
    return stat.type == FileSystemEntityType.file &&
        stat.size == item.size &&
        stat.modified.difference(item.modified).abs() <
            const Duration(seconds: 2);
  }

  Future<void> _open(String path) async {
    final name = p.basename(path);
    log(LogEntry('Opening $name...'));
    try {
      await opener.open(path);
    } on Object catch (e) {
      final noApp =
          e is RemoteException && e.code == FileOpenerService.noAppCode;
      log(
        LogEntry(
          noApp
              ? 'No default app found for $name'
              : 'Cannot open $name: ${describeError(e)}',
          LogLevel.error,
        ),
      );
    }
  }

  void _transferFinished(TransferTask task) {
    // Kept after a failure, as the transfer can be retried.
    if (_opening.containsKey(task)) {
      if (task.status != TransferStatus.completed) return;
      final item = _opening.remove(task)!;
      if (task.endpoint == connection) _previewed[item.path] = task.localPath;
      unawaited(_open(task.localPath));
      return;
    }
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
    await _usbChanges?.cancel();
    await usb.stop();
    await _stopServices();
    unawaited(_nearbyChanges.close());
    local.dispose();
    remote.dispose();
    logs.dispose();
    pairingRequest.dispose();
    super.dispose();
  }
}
