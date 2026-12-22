import 'dart:io';

import 'package:path/path.dart' as p;

const androidStorage = '/storage/emulated/0';

const _androidFolders = [
  androidStorage,
  '/apex',
  '/data',
  '/mnt',
  '/odm',
  '/product',
  '/sdcard',
  '/system',
  '/vendor',
];

/// Lists [path]. Android does not let apps list `/`, `/storage` or
/// `/storage/emulated`, although folders inside can be opened, so there the
/// well-known ones are returned instead.
Future<List<FileSystemEntity>> listFolder(String path) async {
  try {
    return await Directory(path).list(followLinks: false).toList();
  } on FileSystemException {
    if (!Platform.isAndroid) rethrow;
    final result = <FileSystemEntity>[];
    for (final folder in knownFolders(path, await _mounts())) {
      switch (await FileSystemEntity.type(folder, followLinks: false)) {
        case FileSystemEntityType.directory:
          result.add(Directory(folder));
        case FileSystemEntityType.link:
          result.add(Link(folder));
        default:
          break;
      }
    }
    if (result.isEmpty) rethrow;
    return result;
  }
}

/// Folders directly inside [path] that lead to a well-known Android folder or
/// to a memory card in [mounts], the text of /proc/self/mounts.
Set<String> knownFolders(String path, String mounts) {
  final cards = RegExp(
    r'^\S+ (/storage/[^/\s]+) ',
    multiLine: true,
  ).allMatches(mounts).map((match) => match[1]!);
  return {
    for (final folder in [..._androidFolders, ...cards])
      if (p.posix.isWithin(path, folder))
        p.posix.join(
          p.posix.normalize(path),
          p.posix.split(p.posix.relative(folder, from: path)).first,
        ),
  };
}

Future<String> _mounts() async {
  try {
    return await File('/proc/self/mounts').readAsString();
  } on FileSystemException {
    return '';
  }
}
