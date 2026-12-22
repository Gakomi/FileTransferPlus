import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../app/app_model.dart';
import '../app/file_source.dart';
import '../app/pane_controller.dart';
import '../net/log.dart';
import '../net/transfers.dart';
import '../services/file_opener_service.dart';
import 'external_drop.dart';
import 'format.dart';
import 'item_drag.dart';
import 'name_dialog.dart';

class FilePane extends StatefulWidget {
  const FilePane({
    super.key,
    required this.model,
    required this.direction,
    this.canDrag = false,
  });

  final AppModel model;

  /// Upload for the local pane, download for the remote pane.
  final TransferDirection direction;

  /// Whether items can be dragged to the other pane.
  final bool canDrag;

  @override
  State<FilePane> createState() => _FilePaneState();
}

class _FilePaneState extends State<FilePane> {
  final _pathField = TextEditingController();
  final _focus = FocusNode();
  late final PaneController _pane = _isLocal
      ? widget.model.local
      : widget.model.remote;
  String _shownPath = '';
  String? _lastTapped;
  DateTime _lastTapTime = DateTime(0);
  Offset _pressedAt = Offset.zero;

  /// Whether taps add to the selection, for touch screens.
  bool _selecting = false;

  /// Direction of transfers that end in this pane.
  TransferDirection get _incoming =>
      _isLocal ? TransferDirection.download : TransferDirection.upload;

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
    _focus.dispose();
    super.dispose();
  }

  void _syncPath() {
    if (_pane.path == _shownPath) return;
    _pathField.text = _shownPath = _pane.path;
  }

  /// Detects double taps by hand, because onDoubleTap delays every selection.
  void _tap(FileItem item) {
    _focus.requestFocus();
    if (_pane.selection.isEmpty) _selecting = false;
    if (_selecting) {
      _pane.select(item, additive: true);
      return;
    }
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
        _open(item);
      }
      return;
    }
    final keyboard = HardwareKeyboard.instance;
    _pane.select(
      item,
      additive: keyboard.isControlPressed || keyboard.isMetaPressed,
    );
  }

  /// Queues [items], asking first if something would be overwritten.
  Future<void> _send(
    TransferDirection direction,
    List<FileItem> items, {
    String? folder,
  }) async {
    final model = widget.model;
    if (model.connection == null || items.isEmpty) return;
    final conflicts = await model.conflicts(direction, items, folder: folder);
    if (!mounted) return;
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
      queued = items.where((item) => !conflicts.contains(item)).toList();
      if (overwrite) {
        // Only what was confirmed may overwrite.
        await model.transfer(
          direction,
          conflicts,
          folder: folder,
          overwrite: true,
        );
      }
    }
    await model.transfer(direction, queued, folder: folder);
  }

  void _report(String? error) {
    if (error == null || !mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(error)));
  }

  Future<void> _newFolder() async {
    if (_pane.source == null) return;
    final name = await askName(context, title: 'New folder', action: 'Create');
    if (name == null) return;
    try {
      await _pane.createFolder(name);
    } on Object catch (e) {
      _report('Could not create folder: ${describeError(e)}');
    }
  }

  Future<void> _open(FileItem item) async {
    // Opening a program runs it here, with this user's rights.
    if (!_isLocal && FileOpenerService.isProgram(item.name)) {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text('Open "${item.name}"?'),
          content: const Text(
            'This file can run as a program on this device. Only open it if '
            'you trust where it comes from.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('Open'),
            ),
          ],
        ),
      );
      if (confirmed != true) return;
    }
    await widget.model.openFile(_pane, item);
  }

  void _copy() => widget.model.copyToClipboard(_pane, _pane.selection);

  Future<void> _paste(String folder) async {
    final clipboard = widget.model.clipboard;
    final source = _pane.source;
    if (clipboard == null || source == null) return;
    if (identical(clipboard.source, source)) {
      _report(await widget.model.duplicate(_pane, clipboard.items, folder));
    } else {
      await _send(_incoming, clipboard.items, folder: folder);
    }
  }

  Future<void> _rename() async {
    final item = _pane.selection.singleOrNull;
    if (item == null) return;
    final name = await askName(
      context,
      title: 'Rename',
      action: 'Rename',
      initial: item.name,
    );
    if (name == null || name == item.name) return;
    _report(await widget.model.rename(_pane, item, name));
  }

  Future<void> _delete() async {
    final items = _pane.selection;
    if (items.isEmpty) return;
    final what = items.length == 1
        ? '"${items.single.name}"'
        : '${items.length} items';
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Delete $what?'),
        content: Text(
          'This deletes ${items.any((item) => item.isDirectory) ? 'everything inside, too, ' : ''}'
          'from ${_isLocal ? 'this device' : 'the other device'} and cannot be '
          'undone.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          FilledButton(
            autofocus: true,
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    _report(await widget.model.delete(_pane, items));
  }

  /// Opens the menu for [item], or for the folder itself if null.
  void _itemMenu(Offset position, FileItem? item, {bool touch = false}) {
    if (item == null) {
      _pane.clearSelection();
    } else if (!_pane.isSelected(item)) {
      _pane.select(item, additive: _selecting);
    }
    _menu(position, touch: touch);
  }

  /// Opens the menu for the current selection.
  Future<void> _menu(Offset position, {bool touch = false}) async {
    if (_pane.source == null) return;
    _focus.requestFocus();
    final selection = _pane.selection;
    final single = selection.singleOrNull;
    final into = single != null && single.isDirectory ? single : null;
    final overlay =
        Overlay.of(context).context.findRenderObject()! as RenderBox;
    PopupMenuItem<VoidCallback> entry(
      String label,
      IconData icon,
      VoidCallback action, {
      bool enabled = true,
      bool bold = false,
    }) => PopupMenuItem(
      value: action,
      enabled: enabled,
      child: Row(
        children: [
          Icon(icon, size: 18),
          const SizedBox(width: 12),
          Flexible(
            child: Text(
              label,
              overflow: TextOverflow.ellipsis,
              style: bold ? const TextStyle(fontWeight: FontWeight.bold) : null,
            ),
          ),
        ],
      ),
    );
    final action = await showMenu<VoidCallback>(
      context: context,
      position: RelativeRect.fromRect(
        overlay.globalToLocal(position) & Size.zero,
        Offset.zero & overlay.size,
      ),
      items: [
        if (single != null)
          entry(
            'Open',
            Icons.open_in_new,
            () => single.isDirectory ? _pane.open(single.path) : _open(single),
            bold: true,
          ),
        entry(
          _isLocal ? 'Upload' : 'Download',
          _isLocal ? Icons.upload : Icons.download,
          () => _send(widget.direction, selection),
          enabled: selection.isNotEmpty && widget.model.connection != null,
        ),
        entry('Copy', Icons.copy, _copy, enabled: selection.isNotEmpty),
        entry(
          into == null ? 'Paste' : 'Paste into "${into.name}"',
          Icons.paste,
          () => _paste(into?.path ?? _pane.path),
          enabled: widget.model.clipboard != null,
        ),
        entry('Rename', Icons.edit, _rename, enabled: single != null),
        entry('Delete', Icons.delete, _delete, enabled: selection.isNotEmpty),
        const PopupMenuDivider(),
        entry('New folder', Icons.create_new_folder_outlined, _newFolder),
        if (touch && selection.isNotEmpty)
          entry('Select more', Icons.checklist, () => _selecting = true),
      ],
    );
    if (mounted) action?.call();
  }

  bool _accepts(TransferDragPayload payload) =>
      payload.direction == _incoming &&
      _pane.source != null &&
      widget.model.connection != null;

  void _drop(TransferDragPayload payload, {String? folder}) =>
      _send(payload.direction, payload.items(), folder: folder);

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
            child: _dropArea(
              !attached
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
          ),
        ],
      );
    },
  );

  /// Adds shortcuts, the folder's own menu and drop handling to the list.
  Widget _dropArea(Widget list) {
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.keyC, control: true): _copy,
        const SingleActivator(LogicalKeyboardKey.keyV, control: true): () =>
            _paste(_pane.path),
        const SingleActivator(LogicalKeyboardKey.f2): _rename,
        const SingleActivator(LogicalKeyboardKey.delete): _delete,
        const SingleActivator(
          LogicalKeyboardKey.keyN,
          control: true,
          shift: true,
        ): _newFolder,
      },
      child: Focus(
        focusNode: _focus,
        child: ExternalDrop(
          enabled: !_isLocal && _pane.source != null,
          onDrop: (items) => _send(TransferDirection.upload, items),
          onSkipped: (name) => widget.model.log(
            LogEntry(
              'Skipped $name: not a file on this device',
              LogLevel.error,
            ),
          ),
          builder: (context, hovering) => DragTarget<TransferDragPayload>(
            onWillAcceptWithDetails: (details) => _accepts(details.data),
            onAcceptWithDetails: (details) => _drop(details.data),
            builder: (context, dragged, _) => _glow(
              dragged.isNotEmpty || hovering,
              // On release, as both this and a row would react to a press.
              GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () {
                  _focus.requestFocus();
                  _pane.clearSelection();
                },
                onSecondaryTapUp: (details) =>
                    _itemMenu(details.globalPosition, null),
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  supportedDevices: const {
                    PointerDeviceKind.touch,
                    PointerDeviceKind.stylus,
                  },
                  onLongPressStart: (details) =>
                      _itemMenu(details.globalPosition, null, touch: true),
                  child: list,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _glow(bool active, Widget child) {
    final color = Theme.of(context).colorScheme.primary;
    return AnimatedContainer(
      duration: const Duration(milliseconds: 120),
      foregroundDecoration: BoxDecoration(
        borderRadius: BorderRadius.circular(6),
        color: color.withValues(alpha: active ? 0.08 : 0),
        border: Border.all(
          color: color.withValues(alpha: active ? 1 : 0),
          width: 2,
        ),
      ),
      child: child,
    );
  }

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
            tooltip: _isLocal ? 'Upload selected' : 'Download selected',
            icon: Icon(_isLocal ? Icons.upload : Icons.download, size: 20),
            onPressed: canTransfer
                ? () => _send(widget.direction, selection)
                : null,
          ),
          Builder(
            builder: (context) => IconButton(
              tooltip: 'More',
              icon: const Icon(Icons.more_vert, size: 20),
              onPressed: attached
                  ? () {
                      final button = context.findRenderObject()! as RenderBox;
                      _menu(
                        button.localToGlobal(
                          button.size.bottomRight(Offset.zero),
                        ),
                        touch: true,
                      );
                    }
                  : null,
            ),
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
    final content = Semantics(
      selected: selected,
      child: Material(
        color: selected ? colors.secondaryContainer : Colors.transparent,
        child: InkWell(
          onTap: () => _tap(item),
          onTapDown: (details) => _pressedAt = details.globalPosition,
          onSecondaryTapUp: (details) =>
              _itemMenu(details.globalPosition, item),
          // Where items can be dragged, [DraggableItem] handles long presses.
          onLongPress: widget.canDrag
              ? null
              : () => _itemMenu(_pressedAt, item, touch: true),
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
    if (!widget.canDrag) return content;
    final draggable = DraggableItem(
      payload: TransferDragPayload(
        widget.direction,
        () => _pane.isSelected(item) ? _pane.selection : [item],
      ),
      onHold: (position) => _itemMenu(position, item, touch: true),
      child: content,
    );
    if (!item.isDirectory) return draggable;
    return DragTarget<TransferDragPayload>(
      onWillAcceptWithDetails: (details) => _accepts(details.data),
      onAcceptWithDetails: (details) => _drop(details.data, folder: item.path),
      builder: (_, dragged, _) => _glow(dragged.isNotEmpty, draggable),
    );
  }
}
