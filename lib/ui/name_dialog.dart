import 'package:material_ui/material_ui.dart';

import '../net/remote_path.dart';

/// Asks for a file or folder name; returns null if cancelled.
Future<String?> askName(
  BuildContext context, {
  required String title,
  required String action,
  String initial = '',
}) => showDialog<String>(
  context: context,
  builder: (_) => _NameDialog(title: title, action: action, initial: initial),
);

class _NameDialog extends StatefulWidget {
  const _NameDialog({
    required this.title,
    required this.action,
    required this.initial,
  });

  final String title;
  final String action;
  final String initial;

  @override
  State<_NameDialog> createState() => _NameDialogState();
}

class _NameDialogState extends State<_NameDialog> {
  late final _name = TextEditingController.fromValue(_selected(widget.initial));
  String? _error;

  /// Selects the name without its extension, which rarely changes.
  static TextEditingValue _selected(String name) {
    final dot = name.lastIndexOf('.');
    return TextEditingValue(
      text: name,
      selection: TextSelection(
        baseOffset: 0,
        extentOffset: dot > 0 ? dot : name.length,
      ),
    );
  }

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
      setState(() => _error = 'Not a valid name');
    }
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(widget.title),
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
      FilledButton(onPressed: _submit, child: Text(widget.action)),
    ],
  );
}
