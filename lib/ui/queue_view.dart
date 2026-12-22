import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../net/transfers.dart';
import 'format.dart';

class QueueView extends StatelessWidget {
  const QueueView({super.key, required this.transfers});

  final TransferManager transfers;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: transfers,
    builder: (context, _) {
      final tasks = transfers.tasks;
      var active = 0;
      var failed = 0;
      var speed = 0.0;
      for (final task in tasks) {
        if (!task.isFinished) active++;
        if (task.status == TransferStatus.failed) failed++;
        speed += task.bytesPerSecond;
      }
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    'Queue: $active active, $failed failed'
                    '${speed > 0 ? ' · ${formatSize(speed)}/s' : ''}',
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.titleSmall,
                  ),
                ),
                TextButton(
                  onPressed: active < tasks.length
                      ? transfers.clearFinished
                      : null,
                  child: const Text('Clear finished'),
                ),
              ],
            ),
          ),
          Expanded(
            child: tasks.isEmpty
                ? const Center(child: Text('No transfers yet'))
                : ListView.builder(
                    itemCount: tasks.length,
                    itemExtent: 52,
                    itemBuilder: (context, index) =>
                        _TaskRow(task: tasks[index], transfers: transfers),
                  ),
          ),
        ],
      );
    },
  );
}

class _TaskRow extends StatelessWidget {
  const _TaskRow({required this.task, required this.transfers});

  final TransferTask task;
  final TransferManager transfers;

  String get _status => switch (task.status) {
    TransferStatus.queued => 'Queued · ${formatSize(task.size)}',
    TransferStatus.running when task.notice != null => '${task.notice}…',
    TransferStatus.running =>
      '${formatSize(task.transferred)} of ${formatSize(task.size)}'
          ' · ${formatSize(task.bytesPerSecond)}/s'
          ' · ${formatEta(task.size - task.transferred, task.bytesPerSecond)}',
    TransferStatus.completed => 'Completed · ${formatSize(task.size)}',
    TransferStatus.failed => 'Failed: ${task.error}',
    TransferStatus.cancelled => 'Cancelled',
  };

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final isUpload = task.direction == TransferDirection.upload;
    final failed = task.status == TransferStatus.failed;
    final exists = failed && task.errorCode == 'exists';
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12),
      child: Row(
        children: [
          Icon(
            isUpload ? Icons.upload : Icons.download,
            size: 18,
            semanticLabel: isUpload ? 'Upload' : 'Download',
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Tooltip(
                  message: isUpload
                      ? '${task.localPath} → ${task.endpoint}${task.remotePath}'
                      : '${task.endpoint}${task.remotePath} → ${task.localPath}',
                  child: Text(
                    p.basename(task.localPath),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                Text(
                  _status,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12,
                    color: failed ? colors.error : colors.onSurfaceVariant,
                  ),
                ),
                if (task.status == TransferStatus.running)
                  LinearProgressIndicator(value: task.progress),
              ],
            ),
          ),
          if (exists)
            TextButton(
              onPressed: () => transfers.retry(task, overwrite: true),
              child: const Text('Overwrite'),
            )
          else if (failed || task.status == TransferStatus.cancelled)
            IconButton(
              tooltip: 'Retry',
              icon: const Icon(Icons.refresh, size: 18),
              onPressed: () => transfers.retry(task),
            ),
          if (!task.isFinished)
            IconButton(
              tooltip: 'Cancel',
              icon: const Icon(Icons.close, size: 18),
              onPressed: () => transfers.cancel(task),
            ),
        ],
      ),
    );
  }
}
