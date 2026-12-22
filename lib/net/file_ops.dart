import 'dart:io';

import 'package:path/path.dart' as p;

import 'list_folder.dart';
import 'protocol.dart';
import 'remote_path.dart';

/// Changes to files on this device, for the local pane and for peers. Links
/// themselves are changed, never what they point to.

Future<void> renameEntity(String from, String to) async {
  if (from == to) return;
  final type = await _typeOf(from);
  // On Windows and Android, "a" and "A" are the same file.
  final sameFile =
      from.toLowerCase() == to.toLowerCase() &&
      await _exists(to) &&
      await FileSystemEntity.identical(from, to);
  if (!sameFile) await _checkFree(to);
  await _entity(from, type).rename(to);
}

Future<void> deleteEntity(String path) async {
  final type = await _typeOf(path);
  await _delete(path, type);
}

/// Copies a file, or a folder with everything in it. [to] must not exist, and
/// only appears once the copy is complete.
Future<void> copyEntity(String from, String to) async {
  final type = await _typeOf(from);
  await _checkFree(to);
  final folder = await Directory(p.dirname(to)).resolveSymbolicLinks();
  if (type == FileSystemEntityType.directory) {
    final source = await Directory(from).resolveSymbolicLinks();
    if (p.equals(source, folder) || p.isWithin(source, folder)) {
      throw const RemoteException(
        'bad_path',
        'A folder cannot be copied into itself',
      );
    }
  }
  final temp = p.join(folder, '.${randomToken()}$partSuffix');
  try {
    await _copyTree(from, temp, type);
    await _checkFree(to);
    await _entity(temp, type).rename(to);
  } on Object {
    if (await _exists(temp)) await _delete(temp, type);
    rethrow;
  }
}

Future<void> _copyTree(
  String from,
  String to,
  FileSystemEntityType type,
) async {
  switch (type) {
    case FileSystemEntityType.file:
      await File(from).copy(to);
      try {
        await File(to).setLastModified(await File(from).lastModified());
      } on FileSystemException {
        // Not every file system stores it.
      }
    case FileSystemEntityType.link:
      await Link(to).create(await Link(from).target());
    case FileSystemEntityType.directory:
      await Directory(to).create();
      final entities = await Directory(from).list(followLinks: false).toList();
      for (final entity in entities) {
        await _copyTree(
          entity.path,
          p.join(to, p.basename(entity.path)),
          await FileSystemEntity.type(entity.path, followLinks: false),
        );
      }
    default:
      break; // Sockets and pipes have no content to copy.
  }
}

/// Recursive for real folders only, so that links are never followed.
Future<void> _delete(String path, FileSystemEntityType type) => _entity(
  path,
  type,
).delete(recursive: type == FileSystemEntityType.directory);

FileSystemEntity _entity(String path, FileSystemEntityType type) =>
    switch (type) {
      FileSystemEntityType.directory => Directory(path),
      FileSystemEntityType.link => Link(path),
      _ => File(path),
    };

Future<bool> _exists(String path) async =>
    await FileSystemEntity.type(path, followLinks: false) !=
    FileSystemEntityType.notFound;

Future<void> _checkFree(String path) async {
  if (await _exists(path)) {
    throw RemoteException('exists', '"${p.basename(path)}" already exists');
  }
}

/// Refuses drives and storage as a whole, which are never meant.
Future<FileSystemEntityType> _typeOf(String path) async {
  if (p.equals(p.dirname(path), path) || p.equals(path, androidStorage)) {
    throw const RemoteException('denied', 'This folder cannot be changed');
  }
  final type = await FileSystemEntity.type(path, followLinks: false);
  if (type == FileSystemEntityType.notFound) {
    throw const RemoteException('not_found', 'No such file or folder');
  }
  return type;
}
