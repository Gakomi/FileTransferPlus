import 'protocol.dart';
import 'remote_path.dart';

class RemoteEntry {
  const RemoteEntry({
    required this.name,
    required this.isDirectory,
    required this.isLink,
    required this.size,
    required this.modified,
  });

  final String name;
  final bool isDirectory;
  final bool isLink;
  final int size;
  final DateTime modified;
}

/// Control connection to a peer: browsing and transfer bookkeeping.
/// Calls are queued, so one client can be shared freely.
class RemoteClient {
  RemoteClient._(this._connection);

  final FrameConnection _connection;
  Future<void> _tail = Future.value();

  static Future<RemoteClient> connect(
    Endpoint endpoint,
    DeviceIdentity self,
  ) async => RemoteClient._(await FrameConnection.connect(endpoint, self));

  Future<Map<String, Object?>> _call(Map<String, Object?> request) {
    final result = _tail.then((_) async {
      var reply = await _connection.request(request);
      // Sent now and then during long operations, to show it is still there.
      while (reply['working'] == true) {
        reply = await _connection.readReply();
      }
      return reply;
    });
    _tail = result.then(
      (_) {},
      onError: (Object e) {
        // After anything but a clean error reply the stream is out of sync.
        if (e is! RemoteException) _connection.destroy();
      },
    );
    return result;
  }

  /// Lists a folder, folders first. Names this OS can't store are included;
  /// check [isSafeName] before using one in a local path.
  Future<List<RemoteEntry>> list(String path) async {
    final reply = await _call({'op': 'list', 'path': path});
    final entries = <RemoteEntry>[];
    for (final item in reply['entries'] as List? ?? const []) {
      if (item case {
        'name': final String name,
        'dir': final bool isDirectory,
        'link': final bool isLink,
        'size': final int size,
        'mtime': final int mtime,
      }) {
        entries.add(
          RemoteEntry(
            name: name,
            isDirectory: isDirectory,
            isLink: isLink,
            size: size,
            modified: DateTime.fromMillisecondsSinceEpoch(mtime),
          ),
        );
      }
    }
    return entries..sort((a, b) {
      if (a.isDirectory != b.isDirectory) return a.isDirectory ? -1 : 1;
      return a.name.toLowerCase().compareTo(b.name.toLowerCase());
    });
  }

  Future<({int size, DateTime modified})> statFile(String path) async {
    final reply = await _call({'op': 'stat', 'path': path});
    if (reply
        case {'dir': false, 'size': final int size, 'mtime': final int mtime}
        when size >= 0) {
      return (size: size, modified: DateTime.fromMillisecondsSinceEpoch(mtime));
    }
    throw const RemoteException('not_file', 'Not a regular file');
  }

  Future<void> createDirectory(String path) =>
      _call({'op': 'mkdir', 'path': path});

  Future<void> rename(String from, String to) =>
      _call({'op': 'rename', 'path': from, 'to': to});

  /// Deletes a file, or a folder with everything in it.
  Future<void> delete(String path) => _call({'op': 'delete', 'path': path});

  /// Copies a file or folder on the peer itself.
  Future<void> copy(String from, String to) =>
      _call({'op': 'copy', 'path': from, 'to': to});

  Future<String> beginUpload(
    String path,
    int size, {
    required bool overwrite,
  }) async {
    final reply = await _call({
      'op': 'put_begin',
      'path': path,
      'size': size,
      'overwrite': overwrite,
    });
    return reply['upload'] as String;
  }

  Future<void> commitUpload(String upload, DateTime modified) => _call({
    'op': 'put_commit',
    'upload': upload,
    'mtime': modified.millisecondsSinceEpoch,
  });

  Future<void> abortUpload(String upload) =>
      _call({'op': 'put_abort', 'upload': upload});

  void close() => _connection.destroy();
}
