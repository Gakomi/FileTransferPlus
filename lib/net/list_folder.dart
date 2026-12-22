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
///
/// On Windows, `/` lists the drives.
Future<List<FileSystemEntity>> listFolder(String path) async {
  if (Platform.isWindows && path == '/') return _drives();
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

/// Name to show for [path]; a drive `C:\` is `C:`.
String entryName(String path) {
  final name = p.basename(path);
  return name.endsWith(r':\') ? name.substring(0, 2) : name;
}

Future<List<FileSystemEntity>> _drives() async {
  final drives = [
    for (var letter = 65; letter <= 90; letter++)
      Directory('${String.fromCharCode(letter)}:\\'),
  ];
  // A disconnected network drive can take very long to answer.
  final found = await Future.wait([
    for (final drive in drives)
      drive
          .exists()
          .timeout(const Duration(seconds: 2), onTimeout: () => false)
          .onError<FileSystemException>((_, _) => false),
  ]);
  return [
    for (final (index, drive) in drives.indexed)
      if (found[index]) drive,
  ];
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
