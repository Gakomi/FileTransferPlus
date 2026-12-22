import 'package:material_ui/material_ui.dart';

import '../app/app_model.dart';
import '../net/transfers.dart';
import 'connect_bar.dart';
import 'file_pane.dart';
import 'log_view.dart';
import 'pairing_prompt.dart';
import 'queue_view.dart';
import 'split_view.dart';

class HomePage extends StatelessWidget {
  const HomePage({super.key, required this.model});

  final AppModel model;

  @override
  Widget build(BuildContext context) {
    final log = LogView(logs: model.logs);
    final queue = QueueView(transfers: model.transfers);
    final local = FilePane(model: model, direction: TransferDirection.upload);
    final remote = FilePane(
      model: model,
      direction: TransferDirection.download,
    );
    return Scaffold(
      body: PairingPrompt(
        model: model,
        request: model.pairingRequest,
        child: SafeArea(
          child: LayoutBuilder(
            builder: (context, constraints) => Column(
              children: [
                ConnectBar(model: model),
                const Divider(height: 1),
                Expanded(
                  child:
                      constraints.maxWidth >= 800 &&
                          constraints.maxHeight >= 500
                      ? SplitView(
                          axis: Axis.vertical,
                          initialFraction: 0.18,
                          first: log,
                          second: SplitView(
                            axis: Axis.vertical,
                            initialFraction: 0.68,
                            first: SplitView(
                              axis: Axis.horizontal,
                              first: local,
                              second: remote,
                            ),
                            second: queue,
                          ),
                        )
                      : _Tabs(
                          tabs: {
                            'Local': local,
                            'Remote': remote,
                            'Queue': queue,
                            'Log': log,
                          },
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

/// Phone layout: one section at a time.
class _Tabs extends StatelessWidget {
  const _Tabs({required this.tabs});

  final Map<String, Widget> tabs;

  @override
  Widget build(BuildContext context) => DefaultTabController(
    length: tabs.length,
    child: Column(
      children: [
        TabBar(tabs: [for (final name in tabs.keys) Tab(text: name)]),
        Expanded(child: TabBarView(children: tabs.values.toList())),
      ],
    ),
  );
}
