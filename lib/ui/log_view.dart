import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

import '../net/log.dart';
import 'format.dart';

class LogView extends StatelessWidget {
  const LogView({super.key, required this.logs});

  final ValueListenable<List<LogEntry>> logs;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final dark = colors.brightness == Brightness.dark;
    return ColoredBox(
      color: colors.surfaceContainerLowest,
      child: SelectionArea(
        child: ValueListenableBuilder(
          valueListenable: logs,
          // Reversed, so the newest line stays in view at the bottom.
          builder: (context, entries, _) => ListView.builder(
            reverse: true,
            padding: const EdgeInsets.all(8),
            itemCount: entries.length,
            itemBuilder: (context, index) {
              final entry = entries[entries.length - 1 - index];
              return Text(
                '${formatClock(entry.time)}  ${entry.message}',
                style: TextStyle(
                  fontSize: 12,
                  color: switch (entry.level) {
                    LogLevel.info => colors.onSurface,
                    LogLevel.success =>
                      dark ? Colors.green.shade300 : Colors.green.shade800,
                    LogLevel.error => colors.error,
                  },
                ),
              );
            },
          ),
        ),
      ),
    );
  }
}
