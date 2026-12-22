import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import 'client.dart';
import 'log.dart';
import 'protocol.dart';
import 'remote_path.dart';
import 'segment_worker.dart';

enum TransferDirection { upload, download }

enum TransferStatus { queued, running, completed, failed, cancelled }

class TransferTask {
  TransferTask._({
    required this.id,
    required this.endpoint,
    required this.direction,
    required this.localPath,
    required this.remotePath,
    required this.overwrite,
    required this.size,
  });

  final int id;
  final Endpoint endpoint;
  final TransferDirection direction;
  final String localPath;
  final String remotePath;
  bool overwrite;

  int size;
  int transferred = 0;
  double bytesPerSecond = 0;
  TransferStatus status = TransferStatus.queued;

  /// Machine-readable failure, e.g. 'exists' when overwrite is needed.
  String? errorCode;
  String? error;

  /// Set while waiting to reconnect.
  String? notice;

  final List<SegmentWorker> _workers = [];
  final _clock = Stopwatch();
  int _sampleBytes = 0;
  bool _cancelRequested = false;

  double get progress => switch (size) {
    0 => status == TransferStatus.completed ? 1 : 0,
    _ => transferred / size,
  };

  bool get isFinished =>
      status != TransferStatus.queued && status != TransferStatus.running;

  void _reset() {
    transferred = 0;
    _sampleBytes = 0;
    bytesPerSecond = 0;
    errorCode = null;
    error = null;
    notice = null;
    _cancelRequested = false;
    _clock
      ..reset()
      ..start();
  }

  void _advance(int bytes) {
    transferred += bytes;
    _sampleBytes += bytes;
    final elapsed = _clock.elapsedMilliseconds;
    if (elapsed < 500) return;
    final current = _sampleBytes * 1000 / elapsed;
    bytesPerSecond = bytesPerSecond == 0
        ? current
        : bytesPerSecond * 0.6 + current * 0.4;
    _sampleBytes = 0;
    _clock.reset();
  }

  void _checkCancelled() {
    if (_cancelRequested) throw const RemoteException('cancelled', 'Cancelled');
  }
}

/// Transfer queue. Files run concurrently, and large files are split into
/// segments that each use a separate connection and isolate.
class TransferManager extends ChangeNotifier {
  TransferManager({
    required this.self,
    this.maxConcurrentFiles = 3,
    this.maxSegments = 4,
    this.minSegmentSize = 16 * 1024 * 1024,
    this.retryDelays = const [
      Duration(seconds: 1),
      Duration(seconds: 2),
      Duration(seconds: 4),
      Duration(seconds: 8),
      Duration(seconds: 16),
    ],
    this.onLog,
    this.onFinished,
  });

  final DeviceIdentity self;
  final int maxConcurrentFiles;
  final int maxSegments;
  final int minSegmentSize;

  /// Pauses before each reconnection attempt. Progress starts them over.
  final List<Duration> retryDelays;
  final LogSink? onLog;

  /// Called when a task completes, fails or is cancelled while running.
  final void Function(TransferTask task)? onFinished;

  final List<TransferTask> _tasks = [];
  final Set<Future<void>> _running = {};
  int _nextId = 1;
  bool _disposed = false;

  List<TransferTask> get tasks => UnmodifiableListView(_tasks);

  TransferTask enqueue({
    required Endpoint endpoint,
    required TransferDirection direction,
    required String localPath,
    required String remotePath,
    bool overwrite = false,
    int size = 0,
  }) {
    final task = TransferTask._(
      id: _nextId++,
      endpoint: endpoint,
      direction: direction,
      localPath: localPath,
      remotePath: remotePath,
      overwrite: overwrite,
      size: size,
    );
    _tasks.add(task);
    _changed();
    _pump();
    return task;
  }

  /// Queues every file below [localDir]; symbolic links are skipped.
  Future<void> enqueueUploadFolder({
    required Endpoint endpoint,
    required String localDir,
    required String remoteDir,
    bool overwrite = false,
  }) async {
    final client = await RemoteClient.connect(endpoint, self);
    try {
      await client.createDirectory(remoteDir);
      final entities = Directory(localDir)
          .list(recursive: true, followLinks: false);
      await for (final entity in entities) {
        final relative = p.split(p.relative(entity.path, from: localDir));
        final remote = relative.fold(remoteDir, remoteJoin);
        if (entity is Directory) {
          await client.createDirectory(remote);
        } else if (entity is File) {
          enqueue(
            endpoint: endpoint,
            direction: TransferDirection.upload,
            localPath: entity.path,
            remotePath: remote,
            overwrite: overwrite,
            size: await entity.length(),
          );
        }
      }
    } finally {
      client.close();
    }
  }

  /// Queues every file below [remoteDir]; linked folders are skipped because
  /// they can form cycles.
  Future<void> enqueueDownloadFolder({
    required Endpoint endpoint,
    required String remoteDir,
    required String localDir,
    bool overwrite = false,
  }) async {
    final client = await RemoteClient.connect(endpoint, self);
    try {
      final pending = [(remoteDir, localDir)];
      while (pending.isNotEmpty) {
        final (remote, local) = pending.removeLast();
        await Directory(local).create(recursive: true);
        for (final entry in await client.list(remote)) {
          final remotePath = remoteJoin(remote, entry.name);
          if (!isSafeName(entry.name)) {
            _log('Skipped $remotePath: name not allowed here', LogLevel.error);
            continue;
          }
          final localPath = p.join(local, entry.name);
          if (entry.isDirectory) {
            if (!entry.isLink) pending.add((remotePath, localPath));
          } else {
            enqueue(
              endpoint: endpoint,
              direction: TransferDirection.download,
              localPath: localPath,
              remotePath: remotePath,
              overwrite: overwrite,
              size: entry.size,
            );
          }
        }
      }
    } finally {
      client.close();
    }
  }

  void cancel(TransferTask task) {
    if (task.isFinished) return;
    task._cancelRequested = true;
    if (task.status == TransferStatus.queued) {
      task.status = TransferStatus.cancelled;
    }
    for (final worker in task._workers) {
      worker.cancel();
    }
    _changed();
  }

  /// Restarts a failed or cancelled transfer from the beginning.
  void retry(TransferTask task, {bool overwrite = false}) {
    if (task.status != TransferStatus.failed &&
        task.status != TransferStatus.cancelled) {
      return;
    }
    task
      .._reset()
      ..overwrite = task.overwrite || overwrite
      ..status = TransferStatus.queued;
    _changed();
    _pump();
  }

  /// Cancels everything and waits until temporary files are cleaned up.
  Future<void> cancelAll() async {
    _tasks.toList().forEach(cancel);
    await Future.wait(_running.toList());
  }

  void clearFinished() {
    _tasks.removeWhere((task) => task.isFinished);
    _changed();
  }

  @override
  void dispose() {
    _tasks.toList().forEach(cancel);
    _disposed = true;
    super.dispose();
  }

  void _changed() {
    if (!_disposed) notifyListeners();
  }

  void _log(String message, [LogLevel level = LogLevel.info]) =>
      onLog?.call(LogEntry(message, level));

  void _pump() {
    for (final task in _tasks) {
      if (_disposed || _running.length >= maxConcurrentFiles) return;
      if (task.status != TransferStatus.queued) continue;
      late final Future<void> run;
      run = _run(task).whenComplete(() {
        _running.remove(run);
        _pump();
      });
      _running.add(run);
    }
  }

  Future<void> _run(TransferTask task) async {
    task
      .._reset()
      ..status = TransferStatus.running;
    _changed();
    final isUpload = task.direction == TransferDirection.upload;
    final label = '${isUpload ? 'Upload' : 'Download'} of ${task.remotePath}';
    _log('$label started');
    final client = _ControlChannel(this, task);
    try {
      await (isUpload ? _upload(task, client) : _download(task, client));
      task.status = TransferStatus.completed;
      _log('$label completed', LogLevel.success);
    } on Object catch (e) {
      if (task._cancelRequested) {
        task.status = TransferStatus.cancelled;
        _log('$label cancelled');
      } else {
        task
          ..status = TransferStatus.failed
          ..errorCode = e is RemoteException ? e.code : 'error'
          ..error = '$e';
        _log('$label failed: $e', LogLevel.error);
      }
    } finally {
      client.close();
      task
        ..bytesPerSecond = 0
        ..notice = null;
      _changed();
      if (!_disposed) onFinished?.call(task);
    }
  }

  Future<void> _upload(TransferTask task, _ControlChannel client) async {
    final file = File(task.localPath);
    final before = await file.stat();
    if (before.type != FileSystemEntityType.file) {
      throw const RemoteException('not_file', 'Not a regular file');
    }
    task.size = before.size;
    final upload = await client.run(
      (c) =>
          c.beginUpload(task.remotePath, task.size, overwrite: task.overwrite),
    );
    try {
      await _runSegments(
        task,
        (offset, length) => SegmentJob.upload(
          endpoint: task.endpoint,
          self: self,
          localPath: task.localPath,
          uploadId: upload,
          offset: offset,
          length: length,
        ),
      );
      final after = await file.stat();
      if (after.size != before.size || after.modified != before.modified) {
        throw const RemoteException('changed', 'Local file changed');
      }
      task._checkCancelled();
      await client.run((c) => c.commitUpload(upload, before.modified));
    } on Object {
      // Best effort; the server also expires abandoned uploads.
      await client.abortUpload(upload);
      rethrow;
    }
  }

  Future<void> _download(TransferTask task, _ControlChannel client) async {
    final info = await client.run((c) => c.statFile(task.remotePath));
    task.size = info.size;
    await _checkLocalTarget(task);
    final temp = File(
      p.join(p.dirname(task.localPath), '.${randomToken()}$partSuffix'),
    );
    try {
      final file = await temp.open(mode: FileMode.write);
      try {
        await file.truncate(info.size);
      } finally {
        await file.close();
      }
      await _runSegments(
        task,
        (offset, length) => SegmentJob.download(
          endpoint: task.endpoint,
          self: self,
          localPath: temp.path,
          remotePath: task.remotePath,
          offset: offset,
          length: length,
          expectedSize: info.size,
          expectedModified: info.modified.millisecondsSinceEpoch,
        ),
      );
      await temp.setLastModified(info.modified);
      await _checkLocalTarget(task);
      task._checkCancelled();
      await temp.rename(task.localPath);
    } on Object {
      if (await temp.exists()) await temp.delete();
      rethrow;
    }
  }

  static Future<void> _checkLocalTarget(TransferTask task) async {
    final type = await FileSystemEntity.type(task.localPath);
    if (type == FileSystemEntityType.notFound) return;
    if (type != FileSystemEntityType.file || !task.overwrite) {
      throw const RemoteException('exists', 'File already exists');
    }
  }

  /// Runs all segments and waits for every worker to stop, even on failure,
  /// so that no one still writes to the temporary file afterwards.
  Future<void> _runSegments(
    TransferTask task,
    SegmentJob Function(int offset, int length) createJob,
  ) async {
    task._checkCancelled();
    if (task.size == 0) return;
    final count = (task.size / minSegmentSize).ceil().clamp(1, maxSegments);
    final length = (task.size / count).ceil();
    Object? failure;
    await Future.wait([
      for (var offset = 0; offset < task.size; offset += length)
        _runSegment(
          task,
          offset,
          min(length, task.size - offset),
          createJob,
          () => failure != null,
        ).catchError((Object e) {
          if (failure != null) return;
          failure = e;
          for (final worker in task._workers) {
            worker.cancel();
          }
        }),
    ]);
    if (failure case final error?) throw error;
  }

  /// Runs one segment, continuing after its last verified block whenever the
  /// connection is lost.
  Future<void> _runSegment(
    TransferTask task,
    int offset,
    int length,
    SegmentJob Function(int offset, int length) createJob,
    bool Function() isStopped,
  ) async {
    var done = 0;
    var attempt = 0;
    while (done < length) {
      final worker = SegmentWorker(
        createJob(offset + done, length - done),
        onProgress: (bytes) {
          task
            .._advance(bytes)
            ..notice = null;
          _changed();
        },
      );
      task._workers.add(worker);
      try {
        await worker.run();
        return;
      } on Object catch (e) {
        done += worker.verified;
        task.transferred -= worker.unverified;
        if (worker.verified > 0) attempt = 0;
        if (isStopped()) rethrow;
        await _pauseBeforeRetry(task, e, attempt++, isStopped);
      } finally {
        task._workers.remove(worker);
      }
    }
  }

  /// Waits before attempt number [attempt], or rethrows [error] if trying
  /// again is pointless or no longer wanted.
  Future<void> _pauseBeforeRetry(
    TransferTask task,
    Object error,
    int attempt, [
    bool Function()? isStopped,
  ]) async {
    if (!isTransientError(error) || attempt >= retryDelays.length) throw error;
    final notice =
        'Connection lost, retrying (${attempt + 1}/${retryDelays.length})';
    if (task.notice != notice) {
      task
        ..notice = notice
        ..bytesPerSecond = 0;
      _log('${task.remotePath}: $notice: $error', LogLevel.error);
      _changed();
    }
    final clock = Stopwatch()..start();
    while (clock.elapsed < retryDelays[attempt]) {
      if (task._cancelRequested || (isStopped?.call() ?? false)) throw error;
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    task._checkCancelled();
  }
}

/// Control connection of one task. It idles while segments run, so it may be
/// gone when needed again; [run] then reconnects and repeats the call.
class _ControlChannel {
  _ControlChannel(this._manager, this._task);

  final TransferManager _manager;
  final TransferTask _task;
  RemoteClient? _client;

  Future<T> run<T>(Future<T> Function(RemoteClient client) action) async {
    for (var attempt = 0; ; attempt++) {
      try {
        final client = _client ??= await RemoteClient.connect(
          _task.endpoint,
          _manager.self,
        );
        final result = await action(client);
        _task.notice = null;
        return result;
      } on Object catch (e) {
        if (!isTransientError(e)) rethrow;
        close();
        await _manager._pauseBeforeRetry(_task, e, attempt);
      }
    }
  }

  /// Best effort; the server also expires abandoned uploads.
  Future<void> abortUpload(String upload) async {
    try {
      await _client?.abortUpload(upload).timeout(const Duration(seconds: 3));
    } on Object {
      // Nothing left to clean up from this side.
    }
  }

  void close() {
    _client?.close();
    _client = null;
  }
}
