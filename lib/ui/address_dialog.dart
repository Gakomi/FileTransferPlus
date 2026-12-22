import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../app/app_model.dart';

/// Manual connection, for networks that block discovery.
class AddressDialog extends StatefulWidget {
  const AddressDialog({super.key, required this.model});

  final AppModel model;

  @override
  State<AddressDialog> createState() => _AddressDialogState();
}

class _AddressDialogState extends State<AddressDialog> {
  late final _host = TextEditingController(text: widget.model.lastHost);
  late final _port = TextEditingController(text: '${widget.model.lastPort}');
  final _code = TextEditingController();
  String? _hostError;
  String? _portError;
  String? _codeError;

  @override
  void dispose() {
    _host.dispose();
    _port.dispose();
    _code.dispose();
    super.dispose();
  }

  void _connect() {
    final host = _host.text.trim();
    final port = int.tryParse(_port.text) ?? 0;
    final code = _code.text.trim();
    setState(() {
      _hostError = host.isEmpty ? 'Required' : null;
      _portError = port < 1 || port > 65535 ? 'Invalid' : null;
      _codeError = code.isEmpty ? 'Required' : null;
    });
    if (_hostError != null || _portError != null || _codeError != null) return;
    Navigator.pop(context);
    widget.model.connect(host, port, code);
  }

  Widget _field(
    String label,
    TextEditingController controller,
    String? error, {
    bool digits = false,
  }) => TextField(
    controller: controller,
    keyboardType: digits ? TextInputType.number : null,
    inputFormatters: digits ? [FilteringTextInputFormatter.digitsOnly] : null,
    autocorrect: false,
    onSubmitted: (_) => _connect(),
    decoration: InputDecoration(labelText: label, errorText: error),
  );

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('Enter address'),
    scrollable: true,
    content: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        const Text('Find these at the top of the window on the other device.'),
        _field('Host', _host, _hostError),
        _field('Port', _port, _portError, digits: true),
        _field('Pairing code', _code, _codeError),
      ],
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Cancel'),
      ),
      FilledButton(onPressed: _connect, child: const Text('Connect')),
    ],
  );
}
