enum LogLevel { info, success, error }

/// One line of the status console.
class LogEntry {
  LogEntry(this.message, [this.level = LogLevel.info]) : time = DateTime.now();

  final DateTime time;
  final LogLevel level;
  final String message;
}

typedef LogSink = void Function(LogEntry entry);
