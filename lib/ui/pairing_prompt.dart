import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

import '../app/app_model.dart';
import '../net/remote_path.dart';
import '../net/server.dart';

/// Shows a dialog over [child] while another device asks for access.
class PairingPrompt extends StatefulWidget {
  const PairingPrompt({
    super.key,
    required this.request,
    required this.model,
    required this.child,
  });

  final ValueListenable<PairingRequest?> request;
  final AppModel model;
  final Widget child;

  @override
  State<PairingPrompt> createState() => _PairingPromptState();
}

class _PairingPromptState extends State<PairingPrompt> {
  DialogRoute<void>? _dialog;

  @override
  void initState() {
    super.initState();
    widget.request.addListener(_update);
  }

  @override
  void dispose() {
    widget.request.removeListener(_update);
    super.dispose();
  }

  String get _access {
    final share = widget.model.share;
    final what = share.folder == everything
        ? 'all files on this device'
        : share.folder;
    return 'It can then ${share.readOnly ? 'read' : 'read and change'} $what '
        'at any time.';
  }

  void _update() {
    final navigator = Navigator.of(context);
    if (_dialog case final dialog? when dialog.isActive) {
      navigator.removeRoute(dialog);
    }
    _dialog = null;
    final request = widget.request.value;
    if (request == null) return;
    void answer(bool allow) {
      request.respond(allow);
      navigator.pop();
    }

    final dialog = _dialog = DialogRoute<void>(
      context: context,
      barrierDismissible: false,
      builder: (context) => PopScope(
        canPop: false,
        child: AlertDialog(
          title: Text('Allow "${request.name}" to connect?'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                request.number,
                style: Theme.of(context).textTheme.headlineMedium,
              ),
              const SizedBox(height: 8),
              Text(
                'Only allow this if the other device shows the same number. '
                '$_access\n\n'
                'Address: ${request.address}',
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => answer(false),
              child: const Text('Decline'),
            ),
            FilledButton(
              onPressed: () => answer(true),
              child: const Text('Allow'),
            ),
          ],
        ),
      ),
    );
    navigator.push(dialog);
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
