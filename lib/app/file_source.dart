import 'dart:io';

import 'package:path/path.dart' as p;

import '../net/client.dart';
import '../net/file_ops.dart';
import '../net/list_folder.dart';
import '../net/protocol.dart';
import '../net/remote_path.dart';

class FileItem {
  const FileItem({
    required this.path,
    required this.name,
    required this.isDirectory,
    required this.size,
    required this.modified,
  });

  final String path;
  final String name;
  final bool isDirectory;
  final int size;
  final DateTime modified;
}

/// A browsable file system, shown in one pane.
abstract interface class FileSource {
  /// Lists a folder, folders first.
  Future<List<FileItem>> list(String path);
  Future<void> createFolder(String path);
  Future<void> rename(String from, String to);

  /// Deletes a file, or a folder with everything in it.
  Future<void> delete(String path);

  /// Copies a file or folder within this file system.
  Future<void> copy(String from, String to);
  String join(String directory, String name);

  /// The containing folder, or [path] itself at the top.
  String parent(String path);
  bool isWithin(String directory, String path);
}

class LocalSource implements FileSource {
  const LocalSource();

  @override
  Future<List<FileItem>> list(String path) async {
    final items = [
      for (final entity in await listFolder(path)) ?await itemAt(entity.path),
    ];
    return items..sort((a, b) {
      if (a.isDirectory != b.isDirectory) return a.isDirectory ? -1 : 1;
      return a.name.toLowerCase().compareTo(b.name.toLowerCase());
    });
  }

  /// Describes a file or folder; null if it is neither or cannot be read.
  static Future<FileItem?> itemAt(String path) async {
    final stat = await FileStat.stat(path);
    final isDirectory = stat.type == FileSystemEntityType.directory;
    if (!isDirectory && stat.type != FileSystemEntityType.file) return null;
    return FileItem(
      path: path,
      name: entryName(path),
      isDirectory: isDirectory,
      size: isDirectory ? 0 : stat.size,
      modified: stat.modified,
    );
  }

  @override
  Future<void> createFolder(String path) => Directory(path).create();

  @override
  Future<void> rename(String from, String to) => renameEntity(from, to);

  @override
  Future<void> delete(String path) => deleteEntity(path);

  @override
  Future<void> copy(String from, String to) => copyEntity(from, to);

  @override
  String join(String directory, String name) => p.join(directory, name);

  @override
  String parent(String path) => p.dirname(path);

  @override
  bool isWithin(String directory, String path) => p.isWithin(directory, path);
}

/// Browses a peer, reconnecting when the idle control connection was dropped.
class RemoteSource implements FileSource {
  RemoteSource._(this.endpoint, this._self, this._client);

  final Endpoint endpoint;
  final DeviceIdentity _self;
  RemoteClient _client;
  bool _closed = false;

  static Future<RemoteSource> connect(
    Endpoint endpoint,
    DeviceIdentity self,
  ) async => RemoteSource._(
    endpoint,
    self,
    await RemoteClient.connect(endpoint, self),
  );

  Future<T> _call<T>(Future<T> Function(RemoteClient client) action) async {
    final used = _client;
    try {
      return await action(used);
    } on RemoteException {
      rethrow;
    } on Object {
      if (_closed) rethrow;
      if (identical(used, _client)) {
        used.close();
        final fresh = await RemoteClient.connect(endpoint, _self);
        if (_closed) {
          fresh.close();
          rethrow;
        }
        _client = fresh;
      }
      return action(_client);
    }
  }

  @override
  Future<List<FileItem>> list(String path) async => [
    for (final entry in await _call((client) => client.list(path)))
      FileItem(
        path: remoteJoin(path, entry.name),
        name: entry.name,
        isDirectory: entry.isDirectory,
        size: entry.size,
        modified: entry.modified,
      ),
  ];

  @override
  Future<void> createFolder(String path) =>
      _call((client) => client.createDirectory(path));

  /// Runs a change on a connection of its own, so that a long one does not
  /// block browsing. Never repeated, as it may have been done already when the
  /// connection drops.
  Future<void> _change(
    Future<void> Function(RemoteClient client) action,
  ) async {
    final client = await RemoteClient.connect(endpoint, _self);
    try {
      await action(client);
    } on RemoteException catch (e) {
      if (e.code != 'bad_request') rethrow;
      throw const RemoteException(
        'outdated',
        'the other device needs a newer FileTransferPlus',
      );
    } finally {
      client.close();
    }
  }

  @override
  Future<void> rename(String from, String to) =>
      _change((client) => client.rename(from, to));

  @override
  Future<void> delete(String path) => _change((client) => client.delete(path));

  @override
  Future<void> copy(String from, String to) =>
      _change((client) => client.copy(from, to));

  @override
  String join(String directory, String name) => remoteJoin(directory, name);

  @override
  String parent(String path) => p.posix.dirname(path);

  @override
  bool isWithin(String directory, String path) =>
      p.posix.isWithin(directory, path);

  void close() {
    _closed = true;
    _client.close();
  }
}

/// Short, user-facing text for an error from any layer.
String describeError(Object error) => switch (error) {
  SocketException(:final osError, :final message) =>
    osError?.message ?? message,
  FileSystemException(:final osError, :final message) =>
    osError?.message ?? message,
  _ => '$error',
};
