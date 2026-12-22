String formatSize(num bytes) {
  const units = ['B', 'KiB', 'MiB', 'GiB', 'TiB'];
  var value = bytes.toDouble();
  var unit = 0;
  while (value >= 1024 && unit < units.length - 1) {
    value /= 1024;
    unit++;
  }
  return '${value.toStringAsFixed(unit == 0 ? 0 : 1)} ${units[unit]}';
}

String _two(int value) => value.toString().padLeft(2, '0');

String formatDate(DateTime t) =>
    '${t.year}-${_two(t.month)}-${_two(t.day)} ${_two(t.hour)}:${_two(t.minute)}';

String formatClock(DateTime t) =>
    '${_two(t.hour)}:${_two(t.minute)}:${_two(t.second)}';

String formatEta(int remainingBytes, double bytesPerSecond) {
  if (bytesPerSecond <= 0) return '--:--';
  final seconds = (remainingBytes / bytesPerSecond).ceil();
  final minutes = '${_two(seconds ~/ 60 % 60)}:${_two(seconds % 60)}';
  return seconds < 3600 ? minutes : '${seconds ~/ 3600}:$minutes';
}
