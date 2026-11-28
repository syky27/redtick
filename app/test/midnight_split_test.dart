@TestOn('vm')
library;

// A timer / entry that crosses local midnight is saved as one entry per day
// (Redmine stores hours per `spent_on` day).

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:redtick/src/data/offline_queue.dart';
import 'package:redtick/src/data/redmine_service.dart';
import 'package:redtick/src/util/midnight_split.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'redmine_timer_test.dart' show backend, entry;
import 'redmine_write_test.dart' show isoZ;

String ymd(DateTime t) =>
    '${t.year}-${t.month.toString().padLeft(2, '0')}-${t.day.toString().padLeft(2, '0')}';

String? cf(Map<String, dynamic> body, int id) {
  for (final c in (body['custom_fields'] as List? ?? const [])) {
    if (c is Map && c['id'] == id) return c['value'] as String?;
  }
  return null;
}

double hoursOf(Map<String, dynamic> body) => (body['hours'] as num).toDouble();

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  group('splitAtMidnight', () {
    test('same day stays one segment', () {
      final s = DateTime(2026, 11, 24, 9), e = DateTime(2026, 11, 24, 17, 30);
      expect(splitAtMidnight(s, e), [(start: s, end: e)]);
    });

    test('one midnight → two days', () {
      final s = DateTime(2026, 11, 24, 22), e = DateTime(2026, 11, 25, 1, 30);
      final m = DateTime(2026, 11, 25);
      expect(splitAtMidnight(s, e), [(start: s, end: m), (start: m, end: e)]);
    });

    test('several days → one segment per day, nothing lost', () {
      final s = DateTime(2026, 11, 25, 7, 49), e = DateTime(2026, 11, 28, 0, 46);
      final parts = splitAtMidnight(s, e);
      expect(parts.map((p) => p.start.day), [25, 26, 27, 28]);
      expect(parts.first.start, s);
      expect(parts.last.end, e);
      for (var i = 1; i < parts.length; i++) {
        expect(parts[i].start, parts[i - 1].end);
        expect(parts[i].start, DateTime(2026, 11, 25 + i));
      }
    });

    test('ending exactly at midnight adds no empty next day', () {
      final s = DateTime(2026, 11, 24, 22), e = DateTime(2026, 11, 25);
      expect(splitAtMidnight(s, e), [(start: s, end: e)]);
    });

    test('zero length is one segment', () {
      final s = DateTime(2026, 11, 24, 22);
      expect(splitAtMidnight(s, s), [(start: s, end: s)]);
    });

    test('month end rolls over', () {
      final s = DateTime(2026, 11, 30, 23), e = DateTime(2026, 12, 1, 1);
      expect(splitAtMidnight(s, e).last.start, DateTime(2026, 12, 1));
    });
  });

  // A logged-in service over one completed entry (id 1400); returns its row guid.
  Future<(RedmineService, String)> withEntry(http.Client client,
      {OfflineQueue? queue}) async {
    final svc = await RedmineService.create(httpClient: client, queue: queue);
    addTearDown(svc.dispose);
    final list = svc.timeEntries.firstWhere((l) => l.any((e) => !e.isHeader));
    svc.setBaseUrl('https://x');
    svc.login('', 'key');
    final rows = await list.timeout(const Duration(seconds: 5));
    return (svc, rows.firstWhere((e) => !e.isHeader).guid);
  }

  final done = entry(
      id: 1400,
      start: '2026-06-25T07:00:00Z',
      stop: '2026-06-25T08:00:00Z',
      guid: 'past',
      comments: 'past');

  test('stopping a timer that ran past midnight saves one entry per day',
      () async {
    final posts = <Map<String, dynamic>>[], puts = <Map<String, dynamic>>[];
    final (svc, guid) =
        await withEntry(backend(timeEntries: [done], posts: posts, puts: puts));

    final running = svc.timerState.firstWhere((t) => t != null && t.isRunning);
    svc.continueEntry(guid);
    final t = (await running.timeout(const Duration(seconds: 5)))!;
    await Future<void>.delayed(const Duration(milliseconds: 80)); // POST confirms

    final start = DateTime.now().subtract(const Duration(hours: 30));
    expect(await svc.adjustRunningStart(t.guid, start), isTrue);
    final before = DateTime.now();
    final stopped = svc.timerState.firstWhere((x) => x == null);
    expect(svc.stopEntry(t.guid), isTrue);
    await stopped.timeout(const Duration(seconds: 5));
    await Future<void>.delayed(const Duration(milliseconds: 200));

    final days = splitAtMidnight(start, before);
    expect(days.length, greaterThan(1)); // 30h always crosses a midnight

    // The running row is closed at the first midnight…
    final stopPut = puts.last;
    expect(cf(stopPut, 14), isoZ(days.first.end));
    expect(hoursOf(stopPut),
        closeTo(days.first.end.difference(start).inSeconds / 3600, 0.01));

    // …and every later day is its own entry on that day.
    final later = posts.sublist(1); // posts[0] is the timer's start
    expect(later.map((p) => p['spent_on']),
        days.skip(1).map((d) => ymd(d.start)));
    expect(later.map((p) => cf(p, 12)), days.skip(1).map((d) => isoZ(d.start)));
    expect(later.every((p) => p['issue_id'] == 23409), isTrue);
    expect(later.map((p) => cf(p, 13)).toSet().length, later.length,
        reason: 'each day gets its own toggl_guid');

    // No time is lost or invented.
    final total = hoursOf(stopPut) + later.fold(0.0, (a, p) => a + hoursOf(p));
    expect(total, closeTo(30, 0.01));
    expect([stopPut, ...later].every((b) => hoursOf(b) <= 24.0001), isTrue);
  });

  test('stopping a same-day timer still writes a single entry', () async {
    final posts = <Map<String, dynamic>>[], puts = <Map<String, dynamic>>[];
    final (svc, guid) =
        await withEntry(backend(timeEntries: [done], posts: posts, puts: puts));
    final running = svc.timerState.firstWhere((t) => t != null && t.isRunning);
    svc.continueEntry(guid);
    final t = (await running.timeout(const Duration(seconds: 5)))!;
    await Future<void>.delayed(const Duration(milliseconds: 80));

    final stopped = svc.timerState.firstWhere((x) => x == null);
    svc.stopEntry(t.guid);
    await stopped.timeout(const Duration(seconds: 5));
    await Future<void>.delayed(const Duration(milliseconds: 200));

    // (Started seconds ago; only splits if this very test straddles midnight.)
    if (splitAtMidnight(DateTime.now().subtract(const Duration(seconds: 2)),
                DateTime.now())
            .length ==
        1) {
      expect(posts, hasLength(1)); // just the start
      expect(puts, hasLength(1)); // just the stop
    }
  });

  test('editing an entry across midnight keeps day 1 and adds day 2', () async {
    final posts = <Map<String, dynamic>>[], puts = <Map<String, dynamic>>[];
    final (svc, guid) =
        await withEntry(backend(timeEntries: [done], posts: posts, puts: puts));

    final start = DateTime(2026, 6, 25, 22), end = DateTime(2026, 6, 26, 1, 30);
    final midnight = DateTime(2026, 6, 26);
    expect(await svc.updateEntry(guid: guid, start: start, end: end), isTrue);

    expect(puts, hasLength(1));
    expect(puts.single['spent_on'], '2026-06-25');
    expect(hoursOf(puts.single), 2.0);
    expect(cf(puts.single, 14), isoZ(midnight));

    expect(posts, hasLength(1));
    expect(posts.single['spent_on'], '2026-06-26');
    expect(hoursOf(posts.single), 1.5);
    expect(cf(posts.single, 12), isoZ(midnight));
    expect(cf(posts.single, 14), isoZ(end));
    expect(posts.single['issue_id'], 23409);
    expect(posts.single['comments'], 'past');
  });

  test('editing within one day adds no entry', () async {
    final posts = <Map<String, dynamic>>[], puts = <Map<String, dynamic>>[];
    final (svc, guid) =
        await withEntry(backend(timeEntries: [done], posts: posts, puts: puts));
    await svc.updateEntry(
        guid: guid,
        start: DateTime(2026, 6, 25, 9),
        end: DateTime(2026, 6, 25, 11));
    expect(puts, hasLength(1));
    expect(hoursOf(puts.single), 2.0);
    expect(posts, isEmpty);
  });

  test('creating an entry across midnight posts one per day', () async {
    final posts = <Map<String, dynamic>>[];
    final (svc, _) = await withEntry(backend(timeEntries: [done], posts: posts));
    await svc.createEntryAt(
        issueId: 23409,
        projectId: 75,
        start: DateTime(2026, 6, 25, 23),
        end: DateTime(2026, 6, 26, 2));
    expect(posts.map((p) => p['spent_on']), ['2026-06-25', '2026-06-26']);
    expect(posts.map(hoursOf), [1.0, 2.0]);
  });

  test('offline edit across midnight queues the update and the extra day',
      () async {
    final tmp = Directory.systemTemp.createTempSync('redtick_split');
    addTearDown(() => tmp.deleteSync(recursive: true));
    final file = File('${tmp.path}/pending.json');

    var offline = false;
    final online = backend(timeEntries: [done]);
    final client = MockClient((req) async {
      if (offline) throw const SocketException('offline');
      return online
          .send(http.Request(req.method, req.url))
          .then(http.Response.fromStream);
    });
    final (svc, guid) =
        await withEntry(client, queue: OfflineQueue(() async => file));

    offline = true;
    expect(
        await svc.updateEntry(
            guid: guid,
            start: DateTime(2026, 6, 25, 22),
            end: DateTime(2026, 6, 26, 1, 30)),
        isTrue);

    final ops = (jsonDecode(file.readAsStringSync()) as List).cast<Map>();
    expect(ops.map((o) => o['kind']), ['update', 'create']);
    expect(ops[0]['hours'], 2.0);
    expect(ops[1]['hours'], 1.5);
    expect(
        ymd(DateTime.fromMillisecondsSinceEpoch(ops[1]['spentOn'] as int)),
        '2026-06-26');
    expect(svc.currentSyncHealth.pendingWrites, 2);
  });
}
