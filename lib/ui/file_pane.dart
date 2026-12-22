import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../app/app_model.dart';
import '../app/file_source.dart';
import '../app/pane_controller.dart';
import '../net/remote_path.dart';
import '../net/transfers.dart';
import 'format.dart';

class FilePane extends StatefulWidget {
  const FilePane({super.key, required this.model, required this.direction});

  final AppModel model;

  /// Upload for the local pane, download for the remote pane.
  final TransferDirection direction;

  @override
  State<FilePane> createState() => _FilePaneState();
}

class _FilePaneState extends State<FilePane> {
  final _pathField = TextEditingController();
  late final PaneController _pane = _isLocal
      ? widget.model.local
      : widget.model.remote;
  String _shownPath = '';
  String? _lastTapped;
  DateTime _lastTapTime = DateTime(0);

  bool get _isLocal => widget.direction == TransferDirection.upload;

  @override
  void initState() {
    super.initState();
    _pane.addListener(_syncPath);
    _syncPath();
  }

  @override
  void dispose() {
    _pane.removeListener(_syncPath);
    _pathField.dispose();
    super.dispose();
  }

  void _syncPath() {
    if (_pane.path == _shownPath) return;
    _pathField.text = _shownPath = _pane.path;
  }

  /// Detects double taps by hand, because onDoubleTap delays every selection.
  void _tap(FileItem item) {
    final now = DateTime.now();
    final isDouble =
        _lastTapped == item.path &&
        now.difference(_lastTapTime) < const Duration(milliseconds: 400);
    _lastTapped = isDouble ? null : item.path;
    _lastTapTime = now;
    if (isDouble) {
      if (item.isDirectory) {
        _pane.open(item.path);
      } else {
        _transfer([item]);
      }
      return;
    }
    final keyboard = HardwareKeyboard.instance;
    _pane.select(
      item,
      additive: keyboard.isControlPressed || keyboard.isMetaPressed,
    );
  }

  Future<void> _transfer(List<FileItem> items) async {
    final model = widget.model;
    if (model.connection == null || items.isEmpty) return;
    final conflicts = model.conflicts(widget.direction, items);
    var queued = items;
    if (conflicts.isNotEmpty) {
      final overwrite = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('Already exists'),
          content: Text(
            conflicts.length == 1
                ? '"${conflicts.single.name}" already exists in the destination.'
                : '${conflicts.length} items already exist in the destination.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Cancel'),
            ),
            if (conflicts.length < items.length)
              TextButton(
                onPressed: () => Navigator.pop(context, false),
                child: const Text('Skip existing'),
              ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('Overwrite'),
            ),
          ],
        ),
      );
      if (overwrite == null) return;
      if (!overwrite) {
        queued = items.where((item) => !conflicts.contains(item)).toList();
      } else {
        // Only what was confirmed may overwrite.
        final fresh = items.where((item) => !conflicts.contains(item)).toList();
        await model.transfer(widget.direction, conflicts, overwrite: true);
        queued = fresh;
      }
    }
    await model.transfer(widget.direction, queued);
  }

  Future<void> _newFolder() async {
    final name = await showDialog<String>(
      context: context,
      builder: (_) => const _NewFolderDialog(),
    );
    if (name == null) return;
    try {
      await _pane.createFolder(name);
    } on Object catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Could not create folder: ${describeError(e)}')),
      );
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([_pane, widget.model]),
    builder: (context, _) {
      final attached = _pane.source != null;
      final rows = _pane.rows;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _toolbar(attached),
          SizedBox(
            height: 2,
            child: _pane.loading ? const LinearProgressIndicator() : null,
          ),
          if (_isLocal && widget.model.needsStorageAccess)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              child: Row(
                children: [
                  const Expanded(
                    child: Text('Allow file access to browse this device.'),
                  ),
                  TextButton(
                    onPressed: widget.model.requestStorageAccess,
                    child: const Text('Allow'),
                  ),
                ],
              ),
            ),
          if (_pane.error case final error?)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
              child: Text(
                error,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            ),
          Expanded(
            child: !attached
                ? const Center(child: Text('Not connected'))
                : rows.isEmpty && !_pane.loading && _pane.error == null
                ? const Center(child: Text('Empty folder'))
                : LayoutBuilder(
                    builder: (context, constraints) => ListView.builder(
                      itemCount: rows.length,
                      itemExtent: 32,
                      itemBuilder: (context, index) =>
                          _row(rows[index], constraints.maxWidth > 480),
                    ),
                  ),
          ),
        ],
      );
    },
  );

  Widget _toolbar(bool attached) {
    final selection = attached ? _pane.selection : const <FileItem>[];
    final canTransfer = selection.isNotEmpty && widget.model.connection != null;
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 4, 4, 4),
      child: Row(
        children: [
          Text(
            _isLocal ? 'Local' : 'Remote',
            style: Theme.of(context).textTheme.titleSmall,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: TextField(
              controller: _pathField,
              enabled: attached,
              onSubmitted: (value) => _pane.open(value.trim()),
              decoration: const InputDecoration(
                isDense: true,
                border: OutlineInputBorder(),
                hintText: 'Path',
              ),
            ),
          ),
          PopupMenuButton<String>(
            tooltip: 'Go to',
            icon: const Icon(Icons.drive_folder_upload, size: 20),
            enabled: attached,
            onSelected: _pane.open,
            itemBuilder: (_) => [
              for (final MapEntry(key: label, value: path)
                  in widget.model.shortcuts(_pane).entries)
                PopupMenuItem(value: path, child: Text(label)),
            ],
          ),
          IconButton(
            tooltip: 'Parent folder',
            icon: const Icon(Icons.arrow_upward, size: 20),
            onPressed: attached ? _pane.up : null,
          ),
          IconButton(
            tooltip: 'Refresh',
            icon: const Icon(Icons.refresh, size: 20),
            onPressed: attached ? _pane.refresh : null,
          ),
          IconButton(
            tooltip: 'New folder',
            icon: const Icon(Icons.create_new_folder_outlined, size: 20),
            onPressed: attached ? _newFolder : null,
          ),
          IconButton(
            tooltip: _isLocal ? 'Upload selected' : 'Download selected',
            icon: Icon(_isLocal ? Icons.upload : Icons.download, size: 20),
            onPressed: canTransfer ? () => _transfer(selection) : null,
          ),
        ],
      ),
    );
  }

  Widget _row((FileItem, int) row, bool wide) {
    final (item, depth) = row;
    final colors = Theme.of(context).colorScheme;
    final muted = TextStyle(fontSize: 12, color: colors.onSurfaceVariant);
    final expanded = _pane.isExpanded(item);
    final selected = _pane.isSelected(item);
    return Semantics(
      selected: selected,
      child: Material(
        color: selected ? colors.secondaryContainer : Colors.transparent,
        child: InkWell(
          onTap: () => _tap(item),
          onLongPress: () => _pane.select(item, additive: true),
          child: Padding(
            padding: EdgeInsets.only(left: 4 + depth * 16.0, right: 12),
            child: Row(
              children: [
                SizedBox(
                  width: 28,
                  child: item.isDirectory
                      ? IconButton(
                          tooltip: expanded ? 'Collapse' : 'Expand',
                          padding: EdgeInsets.zero,
                          icon: Icon(
                            expanded ? Icons.expand_more : Icons.chevron_right,
                            size: 18,
                          ),
                          onPressed: () => _pane.toggle(item),
                        )
                      : null,
                ),
                Icon(
                  item.isDirectory
                      ? Icons.folder
                      : Icons.insert_drive_file_outlined,
                  size: 18,
                  color: item.isDirectory
                      ? colors.primary
                      : colors.onSurfaceVariant,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    item.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                if (!item.isDirectory)
                  Padding(
                    padding: const EdgeInsets.only(left: 8),
                    child: Text(formatSize(item.size), style: muted),
                  ),
                if (wide)
                  SizedBox(
                    width: 130,
                    child: Text(
                      formatDate(item.modified),
                      textAlign: TextAlign.end,
                      style: muted,
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _NewFolderDialog extends StatefulWidget {
  const _NewFolderDialog();

  @override
  State<_NewFolderDialog> createState() => _NewFolderDialogState();
}

class _NewFolderDialogState extends State<_NewFolderDialog> {
  final _name = TextEditingController();
  String? _error;

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  void _submit() {
    final name = _name.text.trim();
    if (isSafeName(name)) {
      Navigator.pop(context, name);
    } else {
      setState(() => _error = 'Not a valid folder name');
    }
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('New folder'),
    content: TextField(
      controller: _name,
      autofocus: true,
      onSubmitted: (_) => _submit(),
      decoration: InputDecoration(labelText: 'Name', errorText: _error),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Cancel'),
      ),
      FilledButton(onPressed: _submit, child: const Text('Create')),
    ],
  );
}
