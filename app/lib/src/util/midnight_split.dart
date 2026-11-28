/// Cut [start]..[end] at every **local** midnight: one segment per calendar day
/// (Redmine stores hours per `spent_on` day). Always returns ≥ 1 segment.
List<({DateTime start, DateTime end})> splitAtMidnight(
    DateTime start, DateTime end) {
  final out = <({DateTime start, DateTime end})>[];
  var s = start;
  while (true) {
    // Calendar arithmetic (not +24h) so DST days cut at the real midnight.
    final midnight = DateTime(s.year, s.month, s.day + 1);
    if (!end.isAfter(midnight)) break; // ending exactly at 00:00 = no new day
    out.add((start: s, end: midnight));
    s = midnight;
  }
  out.add((start: s, end: end));
  return out;
}
