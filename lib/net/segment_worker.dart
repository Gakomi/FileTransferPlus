import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';

import 'protocol.dart';

/// Size of the individually confirmed blocks. After a connection loss only the
/// current block is sent again.
const _blockSize = 32 * 1024 * 1024;

/// One byte range of a file, moved over its own connection and isolate.
class SegmentJob {
  const SegmentJob.download({
    required this.endpoint,
    required this.self,
    required this.localPath,
    required String remotePath,
    required this.offset,
    required this.length,
    required this.expectedSize,
    required this.expectedModified,
  }) : remote = remotePath,
       isUpload = false;

  const SegmentJob.upload({
    required this.endpoint,
    required this.self,
    required this.localPath,
    required String uploadId,
    required this.offset,
    required this.length,
  }) : remote = uploadId,
       isUpload = true,
       expectedSize = 0,
       expectedModified = 0;

  final Endpoint endpoint;
  final DeviceIdentity self;
  final String localPath;

  /// Remote path for downloads, upload id for uploads.
  final String remote;
  final bool isUpload;
  final int offset;
  final int length;
  final int expectedSize;
  final int expectedModified;
}

/// Runs a [SegmentJob] in a new isolate.
class SegmentWorker {
  SegmentWorker(this.job, {required this.onProgress});

  final SegmentJob job;

  /// Called with the number of bytes moved since the previous call.
  final void Function(int bytes) onProgress;

  /// Bytes from the start of the range known to have arrived intact.
  int verified = 0;
  int _moved = 0;

  /// Bytes reported through [onProgress] that have to be sent again.
  int get unverified => _moved - verified;

  SendPort? _control;
  bool _cancelled = false;

  Future<void> run() async {
    final events = ReceivePort();
    try {
      await Isolate.spawn(
        _entry,
        (job, events.sendPort),
        onError: events.sendPort,
        onExit: events.sendPort,
      );
      await for (final message in events) {
        switch (message) {
          case final SendPort control:
            _control = control;
            if (_cancelled) control.send(null);
          case final int bytes:
            _moved += bytes;
            onProgress(bytes);
          case (block: final int bytes):
            verified += bytes;
          case true:
            return;
          case (final String code, final String text):
            throw RemoteException(code, text);
          default: // Uncaught error or unexpected exit.
            throw const RemoteException('internal', 'Transfer worker failed');
        }
      }
    } finally {
      events.close();
    }
  }

  void cancel() {
    _cancelled = true;
    _control?.send(null);
  }

  static Future<void> _entry((SegmentJob, SendPort) args) async {
    final (job, events) = args;
    final control = ReceivePort();
    final progress = _Progress(events);
    FrameConnection? connection;
    var cancelled = false;
    control.listen((_) {
      cancelled = true;
      connection?.destroy();
    });
    events.send(control.sendPort);
    try {
      connection = await FrameConnection.connect(job.endpoint, job.self);
      if (cancelled) throw const RemoteException('cancelled', 'Cancelled');
      final file = await File(job.localPath)
          .open(mode: job.isUpload ? FileMode.read : FileMode.writeOnlyAppend);
      try {
        final end = job.offset + job.length;
        for (var at = job.offset; at < end; at += _blockSize) {
          final length = min(_blockSize, end - at);
          await file.setPosition(at);
          await (job.isUpload
              ? _upload(job, file, at, length, connection, progress)
              : _download(job, file, at, length, connection, progress));
          progress.flush();
          events.send((block: length));
        }
      } finally {
        await file.close();
      }
      events.send(true);
    } on RemoteException catch (e) {
      events.send((e.code, e.message));
    } on FileSystemException catch (e) {
      events.send(('local_io', e.osError?.message ?? e.message));
    } on Object catch (e) {
      progress.flush();
      events.send((isTransientError(e) ? 'network' : 'internal', '$e'));
    } finally {
      connection?.destroy();
      control.close();
    }
  }

  static Future<void> _download(
    SegmentJob job,
    RandomAccessFile file,
    int offset,
    int length,
    FrameConnection connection,
    _Progress progress,
  ) async {
    final info = await connection.request({
      'op': 'get',
      'path': job.remote,
      'offset': offset,
      'length': length,
    });
    if (info['size'] != job.expectedSize ||
        info['mtime'] != job.expectedModified) {
      throw const RemoteException('changed', 'Remote file changed');
    }
    var remaining = length;
    while (remaining > 0) {
      final frame = await connection.readFrame();
      if (frame.type == FrameType.json) {
        FrameConnection.throwIfError(frame.json);
      }
      final data = frame.payload;
      if (frame.type != FrameType.data ||
          data.isEmpty ||
          data.length > remaining) {
        throw const ProtocolException('Unexpected frame during download');
      }
      await file.writeFrom(data);
      remaining -= data.length;
      progress.add(data.length);
    }
    await connection.readReply();
  }

  static Future<void> _upload(
    SegmentJob job,
    RandomAccessFile file,
    int offset,
    int length,
    FrameConnection connection,
    _Progress progress,
  ) async {
    await connection.sendJson({
      'op': 'put',
      'upload': job.remote,
      'offset': offset,
      'length': length,
    });
    var remaining = length;
    while (remaining > 0) {
      final chunk = await file.read(min(chunkSize, remaining));
      if (chunk.isEmpty) {
        throw const RemoteException('changed', 'Local file changed');
      }
      await connection.sendData(chunk);
      remaining -= chunk.length;
      progress.add(chunk.length);
    }
    await connection.sendJson({});
    await connection.readReply();
  }
}

/// Batches progress so the UI isolate gets at most ten updates a second.
class _Progress {
  _Progress(this._port);

  final SendPort _port;
  final _clock = Stopwatch()..start();
  int _pending = 0;

  void add(int bytes) {
    _pending += bytes;
    if (_clock.elapsedMilliseconds >= 100) flush();
  }

  void flush() {
    if (_pending > 0) _port.send(_pending);
    _pending = 0;
    _clock.reset();
  }
}
