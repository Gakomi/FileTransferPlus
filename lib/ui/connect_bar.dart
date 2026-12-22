import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../app/app_model.dart';
import '../net/discovery.dart';
import 'share_dialog.dart';

class ConnectBar extends StatefulWidget {
  const ConnectBar({super.key, required this.model});

  final AppModel model;

  @override
  State<ConnectBar> createState() => _ConnectBarState();
}

class _ConnectBarState extends State<ConnectBar> {
  late final _host = TextEditingController(text: widget.model.lastHost);
  late final _port = TextEditingController(text: '${widget.model.lastPort}');
  final _code = TextEditingController();
  final _codeFocus = FocusNode();
  String? _hostError;
  String? _portError;
  String? _codeError;

  @override
  void dispose() {
    _host.dispose();
    _port.dispose();
    _code.dispose();
    _codeFocus.dispose();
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
    widget.model.connect(host, port, code);
  }

  void _pick(Peer peer) {
    _host.text = peer.address;
    _port.text = '${peer.port}';
    _code.clear();
    _codeFocus.requestFocus();
  }

  Widget _field(
    String label,
    TextEditingController controller,
    double width,
    String? error, {
    FocusNode? focus,
    bool digits = false,
  }) => SizedBox(
    width: width,
    child: TextField(
      controller: controller,
      focusNode: focus,
      keyboardType: digits ? TextInputType.number : null,
      inputFormatters: digits ? [FilteringTextInputFormatter.digitsOnly] : null,
      autocorrect: false,
      onSubmitted: (_) => _connect(),
      decoration: InputDecoration(
        labelText: label,
        errorText: error,
        isDense: true,
        border: const OutlineInputBorder(),
      ),
    ),
  );

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.model,
    builder: (context, _) {
      final model = widget.model;
      final connected = model.connection != null;
      return Padding(
        padding: const EdgeInsets.fromLTRB(12, 12, 12, 4),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Wrap(
              spacing: 8,
              runSpacing: 8,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                _field('Host', _host, 180, _hostError),
                _field('Port', _port, 90, _portError, digits: true),
                _field(
                  'Pairing code',
                  _code,
                  150,
                  _codeError,
                  focus: _codeFocus,
                ),
                FilledButton(
                  onPressed: model.connecting
                      ? null
                      : connected
                      ? model.disconnect
                      : _connect,
                  child: Text(
                    model.connecting
                        ? 'Connecting…'
                        : connected
                        ? 'Disconnect'
                        : 'Connect',
                  ),
                ),
                OutlinedButton.icon(
                  onPressed: () => showDialog<void>(
                    context: context,
                    builder: (_) => ShareDialog(model: model),
                  ),
                  icon: const Icon(Icons.folder_shared_outlined, size: 18),
                  label: const Text('Sharing'),
                ),
              ],
            ),
            const SizedBox(height: 8),
            _peers(model.discovery),
            const SizedBox(height: 4),
            SelectableText(
              model.sharePort == null
                  ? 'This device: ${model.share.name} · sharing is off'
                  : 'This device: ${model.share.name}'
                        ' · ${model.addresses.join(', ')}'
                        ' · port ${model.sharePort}'
                        ' · pairing code ${model.share.code}',
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ],
        ),
      );
    },
  );

  Widget _peers(DiscoveryService? discovery) {
    if (discovery == null) return const SizedBox.shrink();
    return ListenableBuilder(
      listenable: discovery,
      builder: (context, _) {
        final peers = discovery.peers;
        return SizedBox(
          height: 40,
          child: ListView(
            scrollDirection: Axis.horizontal,
            children: [
              Center(
                child: Text(
                  peers.isEmpty
                      ? 'Looking for devices on this network…'
                      : 'Devices:',
                ),
              ),
              for (final peer in peers)
                Padding(
                  padding: const EdgeInsets.only(left: 8),
                  child: ActionChip(
                    avatar: Icon(
                      peer.platform == 'android'
                          ? Icons.smartphone
                          : Icons.computer,
                      size: 18,
                    ),
                    label: Text(peer.name),
                    tooltip: '${peer.address}:${peer.port}',
                    onPressed: () => _pick(peer),
                  ),
                ),
            ],
          ),
        );
      },
    );
  }
}
