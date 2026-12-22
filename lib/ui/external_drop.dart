import 'dart:io';

import 'package:desktop_drop/desktop_drop.dart';
import 'package:material_ui/material_ui.dart';

import '../app/file_source.dart';

/// Accepts files and folders dragged in from the system's file manager.
/// Does nothing on Android.
class ExternalDrop extends StatefulWidget {
  const ExternalDrop({
    super.key,
    required this.enabled,
    required this.onDrop,
    required this.onSkipped,
    required this.builder,
  });

  /// Off in tests, where the plugin's native library is missing.
  @visibleForTesting
  static bool supported = !Platform.isAndroid;

  final bool enabled;
  final void Function(List<FileItem> items) onDrop;

  /// Called with the name of each item that is not a plain file or folder.
  final void Function(String name) onSkipped;
  final Widget Function(BuildContext context, bool hovering) builder;

  @override
  State<ExternalDrop> createState() => _ExternalDropState();
}

class _ExternalDropState extends State<ExternalDrop> {
  bool _hovering = false;

  @override
  Widget build(BuildContext context) {
    if (!ExternalDrop.supported) return widget.builder(context, false);
    return DropTarget(
      enabled: widget.enabled,
      acceptedKinds: const {DropItemKind.file, DropItemKind.directory},
      // Not while a dialog is open.
      onWillAccept: (_) => ModalRoute.of(context)?.isCurrent ?? true,
      onEnter: (_) => setState(() => _hovering = true),
      onLeave: () => setState(() => _hovering = false),
      onDrop: (details) async {
        final items = await droppedItems(details.items, widget.onSkipped);
        if (mounted) widget.onDrop(items);
      },
      child: widget.builder(context, _hovering),
    );
  }
}

@visibleForTesting
Future<List<FileItem>> droppedItems(
  List<DropItem> dropped,
  void Function(String name) onSkipped,
) async {
  final items = <FileItem>[];
  for (final item in dropped) {
    // Promised files are temporary and gone before the upload starts.
    final (name, path, promised) = switch (item) {
      DropFileItem() => (item.name, item.localPath, item.isPromised),
      DropDirectoryItem() => (item.name, item.localPath, item.isPromised),
      DropStringItem() => (null, null, false),
    };
    if (name == null) continue;
    final found = path == null || promised
        ? null
        : await LocalSource.itemAt(path);
    found == null ? onSkipped(name) : items.add(found);
  }
  return items;
}
