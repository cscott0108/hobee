import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hobee/archive_lag.dart';

void main() {
  final now = DateTime.utc(2026, 12, 18, 20);
  int secsAgo(Duration d) => now.subtract(d).millisecondsSinceEpoch ~/ 1000;

  setUp(() {
    ArchiveLag.reset();
    ArchiveLag.auto = true;
  });
  tearDown(() {
    ArchiveLag.auto = false;
    ArchiveLag.reset();
  });

  test('delay text: hours under a day, then days with one decimal', () {
    expect(lagText(const Duration(minutes: 20)), '1 hour');
    expect(lagText(const Duration(hours: 5, minutes: 40)), '5 hours');
    expect(lagText(const Duration(hours: 26, minutes: 24)), '1.1 days');
    expect(lagText(const Duration(days: 3, hours: 12)), '3.5 days');
  });

  test('measures from the freshest busy subreddit, and checks at most every 15 minutes', () async {
    var calls = 0;
    ArchiveLag.newestIn = (sub) async {
      calls++;
      return sub == 'AskReddit' ? secsAgo(const Duration(hours: 30)) : secsAgo(const Duration(hours: 26));
    };
    await ArchiveLag.check(now: now);
    expect(ArchiveLag.behind.value, const Duration(hours: 26));
    expect(calls, ArchiveLag.probes.length);
    await ArchiveLag.check(now: now.add(const Duration(minutes: 5)));
    expect(calls, ArchiveLag.probes.length, reason: 'too soon to ask again');
  });

  test('an unreachable archive changes nothing', () async {
    ArchiveLag.newestIn = (_) async => throw Exception('timed out');
    await ArchiveLag.check(now: now);
    expect(ArchiveLag.behind.value, isNull);
  });

  testWidgets('the notice shows only while the archive is behind, and stays closed until it catches up', (t) async {
    await t.pumpWidget(const MaterialApp(home: Scaffold(body: ArchiveLagNotice())));
    expect(find.byKey(const Key('archive-lag')), findsNothing);

    ArchiveLag.behind.value = const Duration(hours: 1);
    await t.pump();
    expect(find.byKey(const Key('archive-lag')), findsNothing, reason: 'an hour is normal');

    ArchiveLag.behind.value = const Duration(hours: 26, minutes: 24);
    await t.pump();
    expect(find.textContaining('in 1.1 days'), findsOneWidget);

    await t.tap(find.byTooltip('Close'));
    await t.pump();
    expect(find.byKey(const Key('archive-lag')), findsNothing);

    // Caught up, then behind again: it comes back.
    ArchiveLag.newestIn = (_) async => secsAgo(const Duration(minutes: 10));
    await t.runAsync(() => ArchiveLag.check(now: now));
    expect(ArchiveLag.dismissed.value, isFalse);
    ArchiveLag.behind.value = const Duration(hours: 5);
    await t.pump();
    expect(find.textContaining('in 5 hours'), findsOneWidget);
  });
}
