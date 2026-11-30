/// Pure time formatting helpers — no data, no fake people, no lists.
class TimeFormat {
  /// "4m", "3h", "2d" ago, relative to now.
  static String timeLabel(DateTime t) {
    final diff = DateTime.now().difference(t);
    if (diff.inMinutes < 60) return '${diff.inMinutes}m';
    if (diff.inHours < 24) return '${diff.inHours}h';
    return '${diff.inDays}d';
  }

  /// "21:00" clock label.
  static String clockLabel(DateTime t) {
    final h = t.hour.toString().padLeft(2, '0');
    final m = t.minute.toString().padLeft(2, '0');
    return '$h:$m';
  }
}
