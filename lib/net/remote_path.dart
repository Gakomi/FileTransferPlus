import 'dart:io';

import 'package:path/path.dart' as p;

import 'protocol.dart';

/// Suffix of incomplete files; hidden from remote listings.
const partSuffix = '.ftpart';

final _windowsReserved = RegExp(
  r'^(con|prn|aux|nul|com[0-9]|lpt[0-9])(\..*)?$',
  caseSensitive: false,
);

/// Whether [name] is a single path component that this OS can store safely.
/// Applied to every name received from a peer, in both directions.
bool isSafeName(String name, {bool? windows}) {
  if (name.isEmpty || name == '.' || name == '..') return false;
  if (name.contains('/') || name.contains('\x00')) return false;
  if (windows ?? Platform.isWindows) {
    if (name.contains(RegExp(r'[<>:"\\|?*\x00-\x1f]'))) return false;
    if (name.endsWith('.') || name.endsWith(' ')) return false;
    if (_windowsReserved.hasMatch(name)) return false;
  }
  return true;
}

/// Joins protocol paths, which are always '/'-separated and rooted at '/'.
String remoteJoin(String dir, String name) =>
    dir.endsWith('/') ? '$dir$name' : '$dir/$name';

/// Shares the whole file system: protocol paths are then the real ones. On
/// Windows, `/` lists the drives and `/C:/Users` is `C:\Users`.
const everything = '/';

/// The real path for [remote] when [everything] is shared.
String systemPath(String remote, {bool? windows}) {
  final isWindows = windows ?? Platform.isWindows;
  var parts = remote.split('/').where((s) => s.isNotEmpty).toList();
  var root = '/';
  if (isWindows && parts.isNotEmpty) {
    root = '${parts.first}\\';
    parts = parts.sublist(1);
  }
  if ((isWindows && root != '/' && !RegExp(r'^[A-Za-z]:\\$').hasMatch(root)) ||
      !parts.every((name) => isSafeName(name, windows: isWindows))) {
    throw const RemoteException('bad_path', 'Invalid path');
  }
  return (isWindows ? p.windows : p.posix).joinAll([root, ...parts]);
}

/// Maps protocol paths onto what is shared: [everything], or one folder that
/// they cannot leave.
class SharedRoot {
  SharedRoot._(this.path);

  /// Canonical path of the shared folder.
  final String path;

  static Future<SharedRoot> open(String directory) async => SharedRoot._(
    directory == everything
        ? everything
        : await Directory(directory).resolveSymbolicLinks(),
  );

  /// Returns the local path for [remote]. The target may not exist yet, but
  /// its nearest existing ancestor must really be inside the shared folder.
  Future<String> resolve(String remote) async {
    if (path == everything) return systemPath(remote);
    final parts = remote.split('/').where((s) => s.isNotEmpty).toList();
    if (!parts.every(isSafeName)) {
      throw const RemoteException('bad_path', 'Invalid path');
    }
    final full = p.joinAll([path, ...parts]);
    var probe = full;
    while (probe != path &&
        await FileSystemEntity.type(probe, followLinks: false) ==
            FileSystemEntityType.notFound) {
      probe = p.dirname(probe);
    }
    if (!await contains(probe)) {
      throw const RemoteException(
        'denied',
        'Path is outside the shared folder',
      );
    }
    return full;
  }

  /// Whether the existing entity at [local], with links followed, is inside.
  Future<bool> contains(String local) async {
    if (path == everything) return true;
    try {
      final real = await File(local).resolveSymbolicLinks();
      return p.equals(real, path) || p.isWithin(path, real);
    } on FileSystemException {
      return false;
    }
  }
}
