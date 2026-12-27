/// Formats a byte count as `B`, `KB`, `MB`, `GB`, or `TB`.
///
/// Example: `0` -> `0 B`, `1536` -> `1.5 KB`, `5242880` -> `5.0 MB`.
String formatBytes(int bytes) {
  if (bytes <= 0) return '0 B';
  if (bytes < 1024) return '$bytes B';
  const units = ['KB', 'MB', 'GB', 'TB'];
  var value = bytes / 1024;
  var unitIndex = 0;
  while (value >= 1024 && unitIndex < units.length - 1) {
    value /= 1024;
    unitIndex++;
  }
  return '${value.toStringAsFixed(1)} ${units[unitIndex]}';
}
