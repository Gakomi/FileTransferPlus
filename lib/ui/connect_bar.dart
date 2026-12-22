import 'package:material_ui/material_ui.dart';

import '../app/app_model.dart';
import '../services/discovery_service.dart';
import 'address_dialog.dart';
import 'share_dialog.dart';

/// Top toolbar: nearby devices, connected with one click.
class ConnectBar extends StatelessWidget {
  const ConnectBar({super.key, required this.model});

  final AppModel model;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: model,
    builder: (context, _) => Padding(
      padding: const EdgeInsets.fromLTRB(12, 12, 12, 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          StreamBuilder(
            stream: model.nearbyChanges,
            builder: (context, _) => _pill(context, model.nearby),
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              if (model.connecting)
                FilledButton(
                  onPressed: model.cancelConnect,
                  child: const Text('Cancel'),
                )
              else if (model.connection != null)
                FilledButton(
                  onPressed: model.disconnect,
                  child: const Text('Disconnect'),
                ),
              OutlinedButton.icon(
                onPressed: model.connecting
                    ? null
                    : () => _open(context, AddressDialog(model: model)),
                icon: const Icon(Icons.keyboard, size: 18),
                label: const Text('Enter address'),
              ),
              OutlinedButton.icon(
                onPressed: () => _open(context, ShareDialog(model: model)),
                icon: const Icon(Icons.folder_shared_outlined, size: 18),
                label: const Text('Sharing'),
              ),
              if (model.comparisonNumber case final number?)
                Text(
                  'Choose Allow on ${model.device?.name} if it shows $number',
                  style: Theme.of(context).textTheme.titleMedium,
                ),
            ],
          ),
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
    ),
  );

  static void _open(BuildContext context, Widget dialog) =>
      showDialog<void>(context: context, builder: (_) => dialog);

  Widget _pill(BuildContext context, List<DiscoveredDevice> nearby) {
    final colors = Theme.of(context).colorScheme;
    // Keep the device in use visible even if its announcements stop.
    final active = model.device;
    final devices = [
      if (active != null && !nearby.any((d) => d.id == active.id)) active,
      ...nearby,
    ];
    return Container(
      height: 48,
      decoration: ShapeDecoration(
        color: colors.surfaceContainerHigh,
        shape: const StadiumBorder(),
      ),
      clipBehavior: Clip.antiAlias,
      child: ListView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 16),
        children: [
          Icon(
            model.connection == null ? Icons.cast : Icons.cast_connected,
            color: colors.primary,
          ),
          const SizedBox(width: 8),
          Center(
            child: Text(
              devices.isEmpty
                  ? 'Looking for nearby devices…'
                  : 'Nearby devices',
            ),
          ),
          for (final device in devices)
            Padding(
              padding: const EdgeInsets.only(left: 8),
              child: Center(child: _chip(device)),
            ),
        ],
      ),
    );
  }

  Widget _chip(DiscoveredDevice device) {
    final active = model.device?.id == device.id;
    final usb = device.connectionType == ConnectionType.usb;
    return ChoiceChip(
      avatar: active && model.connecting
          ? const CircularProgressIndicator(strokeWidth: 2)
          : Icon(switch (device.platform) {
              'windows' => Icons.window,
              'linux' => Icons.terminal,
              'android' => Icons.android,
              _ => Icons.devices,
            }, size: 18),
      showCheckmark: false,
      label: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(device.name),
          const SizedBox(width: 6),
          Icon(
            usb ? Icons.usb : Icons.wifi,
            size: 16,
            semanticLabel: usb ? 'USB' : 'Wi-Fi',
          ),
        ],
      ),
      tooltip: usb
          ? 'USB cable'
          : 'Wi-Fi · ${device.platform} · ${device.host}:${device.port}',
      selected: active,
      // The active device stays enabled, as a disabled chip looks unavailable.
      onSelected: model.connecting && !active
          ? null
          : (_) {
              if (!active) model.connectTo(device);
            },
    );
  }
}
