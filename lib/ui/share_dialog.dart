import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../app/app_model.dart';
import '../net/protocol.dart';
import '../net/remote_path.dart';

/// Settings for what this device offers to others.
class ShareDialog extends StatefulWidget {
  const ShareDialog({super.key, required this.model});

  final AppModel model;

  @override
  State<ShareDialog> createState() => _ShareDialogState();
}

class _ShareDialogState extends State<ShareDialog> {
  late final _name = TextEditingController(text: widget.model.share.name);
  late final _folder = TextEditingController(text: widget.model.share.folder);
  late String _code = widget.model.share.code;
  late bool _enabled = widget.model.share.enabled;
  late bool _readOnly = widget.model.share.readOnly;
  String? _nameError;
  String? _folderError;

  @override
  void dispose() {
    _name.dispose();
    _folder.dispose();
    super.dispose();
  }

  void _save() {
    final name = _name.text.trim();
    final folder = _folder.text.trim();
    setState(() {
      _nameError = name.isEmpty ? 'Required' : null;
      _folderError = folder == everything
          ? null
          : !p.isAbsolute(folder)
          ? 'Enter a full path'
          : FileSystemEntity.isFileSync(folder)
          ? 'This is a file'
          : null;
    });
    if (_nameError != null || _folderError != null) return;
    widget.model.updateShare(
      ShareSettings(
        name: name.length > 64 ? name.substring(0, 64) : name,
        code: _code,
        folder: folder,
        enabled: _enabled,
        readOnly: _readOnly,
      ),
    );
    Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('Sharing'),
    scrollable: true,
    content: SizedBox(
      width: 440,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('Let other devices connect'),
            value: _enabled,
            onChanged: (value) => setState(() => _enabled = value),
          ),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('Read-only'),
            subtitle: const Text('Others can download but not upload'),
            value: _readOnly,
            onChanged: (value) => setState(() => _readOnly = value),
          ),
          const SizedBox(height: 8),
          TextField(
            controller: _name,
            decoration: InputDecoration(
              labelText: 'Device name',
              errorText: _nameError,
            ),
          ),
          const SizedBox(height: 8),
          TextField(
            controller: _folder,
            decoration: InputDecoration(
              labelText: 'Shared folder',
              helperText: '/ shares all files',
              errorText: _folderError,
            ),
          ),
          TextButton(
            onPressed: () => _folder.text = widget.model.local.path,
            child: const Text('Use folder open in the local pane'),
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              Expanded(child: SelectableText('Pairing code: $_code')),
              TextButton(
                onPressed: () => setState(() => _code = generatePairingCode()),
                child: const Text('New code'),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Text(
            'Anyone with the code can open everything shared here. '
            'Connections are encrypted.',
            style: Theme.of(context).textTheme.bodySmall,
          ),
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Cancel'),
      ),
      FilledButton(onPressed: _save, child: const Text('Save')),
    ],
  );
}
