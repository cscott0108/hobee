import 'dart:async';
import 'package:flutter_test/flutter_test.dart';
import 'package:hobee/app_active.dart';
import 'package:hobee/archive.dart' show ArchiveConfig, ArchiveProvider;
import 'package:hobee/archive_lag.dart';
import 'package:hobee/background.dart';
import 'package:hobee/db.dart';
import 'package:hobee/following.dart';
import 'package:hobee/follows.dart';
import 'package:hobee/models.dart';
import 'package:hobee/pace_log.dart';
import 'package:hobee/page_check.dart';
import 'package:hobee/public_sources.dart' show KeepFresh, PublicFail, PublicPage, Redlib, RedlibConfig;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// Fake Arctic Shift: each entry has posts at fixed times; pages of [size], newest first.
class FakeArchive {
  final Map<String, List<int>> times; // follow key -> created_utc values
  final calls = <String>[];
  final failing = <String>{};
  int size = 3;
  FakeArchive(this.times);

  Future<List<Map<String, dynamic>>> page(Follow f, {int? after, int? before, int limit = 100}) async {
    calls.add('${f.label} after=$after before=$before');
    if (failing.contains(f.label)) throw Exception('HTTP 500');
    final ts = (times[f.label] ?? const <int>[]).where((t) => (after == null || t > after) && (before == null || t < before)).toList()
      ..sort((a, b) => b.compareTo(a));
    return [
      for (final t in ts.take(limit < size ? limit : size))
        {
          'id': '${f.name}_$t', 'title': 't', 'subreddit': f.kind == FollowKind.sub ? f.name : 'any', 'author': f.kind == FollowKind.user ? f.name : 'a',
          'permalink': '/p', 'created_utc': t, 'url': 'https://i.redd.it/${f.name}$t.jpg', 'post_hint': 'image',
          'all_awardings': const [], 'retrieved_on': 1,
        }
    ];
  }
}

void main() {
  late int pid;
  late String src;
  late FakeArchive fake;
  final t0 = DateTime.utc(2026, 11, 24, 12);

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    SharedPreferences.setMockInitialValues({});
  });

  setUp(() async {
    final d = await Db.db;
    for (final t in ['follows', 'profiles', 'posts', 'cursors']) {
      await d.delete(t);
    }
    pid = await FollowStore.createProfile('Test');
    await FollowStore.add(pid, parseFollowList('r/aa r/bb r/cc u/ddd').follows);
    src = followingKey(pid);
    fake = FakeArchive({
      'r/aa': [100, 90, 80, 70, 60],
      'r/bb': [95, 85],
      'r/cc': [],
      'u/ddd': [99, 89, 79, 69],
    });
    Following.fetchPage = fake.page;
    Following.budget = 2;
    Following.pageSize = 3;
    Following.refreshSize = 3;
    Following.fillPages = 10;
    Following.fillPosts = 500;
    Following.minGap = Duration.zero;
    Following.maxGap = Duration.zero;
    Following.gap = Duration.zero;
    Following.minRest = () => Duration.zero; // the learned rest alone; the floor has its own test
    Following.retryPause = Duration.zero;
    Following.debugReset();
  });

  Future<int> posts() async => (await Db.load(src)).length;

  test('a refresh round goes through every entry in small batches, then pages back', () async {
    expect(await Following.fetchMore(src, now: t0), greaterThan(0));
    expect(fake.calls.length, 2, reason: 'budget of 2 requests per call');
    expect(followingStatus.value, startsWith('Checking for newer posts: 2 of 4'));
    await Following.fetchMore(src, now: t0);
    expect(fake.calls.length, 4);
    expect(followingStatus.value, startsWith('All 4 checked'));
    // newest 3 of aa, both of bb, none of cc, newest 3 of dd
    expect(await posts(), 3 + 2 + 0 + 3);

    // Paging back: only aa and dd have more; aa's oldest loaded post (80) is newer than dd's (79), so aa goes first.
    await Following.fetchMore(src, now: t0);
    expect(fake.calls.skip(4), ['r/aa after=null before=80', 'u/ddd after=null before=79']);
    expect(await posts(), 5 + 2 + 4);
    // Everything is loaded now.
    expect(await Following.fetchMore(src, now: t0), -1);
    expect((await Db.cursor(src)).$2, isTrue, reason: 'source marked done');
  });

  test('pull-to-refresh skips entries checked in the last 30 minutes, later asks only for newer posts', () async {
    Following.budget = 10;
    await Following.fetchMore(src, now: t0);
    fake.calls.clear();
    Following.forceFull(src); // pull-to-refresh
    await Following.fetchMore(src, fromStart: true, now: t0.add(const Duration(minutes: 10)));
    expect(fake.calls, isEmpty, reason: 'nothing to refresh within 30 minutes, and everything older is already loaded');
    fake.calls.clear();
    fake.times['r/aa'] = [130, ...fake.times['r/aa']!];
    Following.debugReset();
    Following.forceFull(src);
    await Following.fetchMore(src, fromStart: true, now: t0.add(const Duration(minutes: 31)));
    expect(fake.calls, contains('r/aa after=100 before=null'));
    expect(fake.calls, contains('u/ddd after=99 before=null'));
    expect((await Db.load(src)).any((p) => p.id == 'aa_130'), isTrue);
  });

  test('a failing entry is retried once at the end of the round, then counted', () async {
    Following.budget = 10;
    fake.failing.add('r/bb');
    await Following.fetchMore(src, now: t0);
    expect(fake.calls.where((c) => c.startsWith('r/bb')).length, 2);
    expect(followingStatus.value, contains('1 failed'));
    expect(await posts(), greaterThan(0));
  });

  test('archive down (HTTP 5xx): the round stops, the pages wait without failing, and the next round asks them', () async {
    Following.outageAfter = 2;
    addTearDown(() => Following.outageAfter = 5);
    Following.budget = 10;
    var down = true;
    final asked = <String>[];
    Following.fetchPage = (f, {after, before, limit = 100}) {
      asked.add(f.label);
      if (down) throw Exception('server error (HTTP 530)');
      return fake.page(f, after: after, before: before, limit: limit);
    };
    await Following.fetchMore(src, now: t0);
    expect(asked, hasLength(2), reason: 'stops after outageAfter server errors in a row');
    expect(Following.archiveDown.value, '530');
    expect(followingStatus.value, contains('Arctic Shift is down (HTTP 530) · 4 pages wait for it'));
    expect(followingStatus.value, isNot(contains('failed')));
    expect(Following.refreshing(src), isFalse, reason: 'no more asking this round');
    expect((await Following.statesOf(pid)).values.every((s) => s.fails == 0), isTrue, reason: 'not the pages\' fault');
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect((await PaceLog.all()).lastWhere((e) => e.kind == 'round_end').note, contains('archive_down=530;waiting=4'));

    // It's back: the next round asks every page it missed.
    down = false;
    asked.clear();
    await Following.fetchMore(src, fromStart: true, now: t0.add(const Duration(minutes: 1)));
    expect(asked.toSet(), {'r/aa', 'r/bb', 'r/cc', 'u/ddd'});
    expect(Following.archiveDown.value, isNull);
    expect(await posts(), greaterThan(0));
  });

  test('Arctic Shift switched off: Following asks it nothing, and your Redlib takes over', () async {
    Following.budget = 10;
    ArchiveConfig.enabled.value = {};
    addTearDown(() => ArchiveConfig.enabled.value = {ArchiveProvider.arcticShift});
    await Following.fetchMore(src, now: t0);
    expect(fake.calls, isEmpty);
    expect(followingStatus.value, contains('Arctic Shift is off'));
    expect(Following.refreshing(src), isFalse);
    expect(Following.mirrorWanted(src, now: t0), isTrue, reason: 'off counts as behind: the Redlib pass runs');

    // Back on: the round asks every page again.
    ArchiveConfig.enabled.value = {ArchiveProvider.arcticShift};
    await Following.fetchMore(src, fromStart: true, now: t0.add(const Duration(minutes: 1)));
    expect(fake.calls, isNotEmpty);
  });

  test('a Redlib pass says how long it has left', () {
    String left(int done, int total, int elapsedS, int gapS) =>
        Following.mirrorLeft(done: done, total: total, elapsed: Duration(seconds: elapsedS), gap: Duration(seconds: gapS));
    expect(left(0, 70, 0, 10), ' · ~19 min left', reason: 'from the pace: 70 x 15.5 s');
    expect(left(0, 70, 0, 3), ' · ~6 min left', reason: 'Fast catch-up: 70 x 5 s');
    expect(left(10, 70, 60, 3), ' · ~6 min left', reason: 'from the real time: 6 s a page so far, 60 left');
    expect(left(60, 70, 360, 3), ' · ~1 min left');
    expect(left(69, 70, 360, 3), ' · <1 min left');
    expect(left(70, 70, 360, 3), '');
  });

  test('refresh of an entry with posts asks for a small page of newer posts only', () async {
    Following.budget = 10;
    Following.refreshSize = 1;
    final sizes = <int>[];
    Following.fetchPage = (f, {after, before, limit = 100}) {
      if (after != null) sizes.add(limit);
      return fake.page(f, after: after, before: before, limit: limit);
    };
    await Following.fetchMore(src, now: t0);
    Following.debugReset();
    Following.forceFull(src);
    await Following.fetchMore(src, fromStart: true, now: t0.add(const Duration(hours: 1)));
    expect(sizes, isNotEmpty);
    expect(sizes.every((s) => s == 1), isTrue);
  });

  test('posts are saved without the archive fields the app never reads', () async {
    Following.budget = 10;
    await Following.fetchMore(src, now: t0);
    final ps = await Db.load(src);
    expect(ps, isNotEmpty);
    expect(ps.every((p) => !p.raw.containsKey('all_awardings') && !p.raw.containsKey('retrieved_on')), isTrue);
    expect(ps.every((p) => p.media.isNotEmpty), isTrue);
  });

  test('empty profile says so and is done', () async {
    final empty = await FollowStore.createProfile('Empty');
    expect(await Following.fetchMore(followingKey(empty), now: t0), -1);
    expect(followingStatus.value, contains('no subreddits or users'));
  });

  test('adaptive gap: doubles after a slow-down, eases back after successes, within limits', () {
    final (minG, maxG) = (Following.minGap, Following.maxGap);
    Following.minGap = const Duration(seconds: 3);
    Following.maxGap = const Duration(seconds: 15);
    var g = const Duration(seconds: 3);
    g = Following.nextGap(g, busy: true);
    expect(g.inSeconds, 6);
    g = Following.nextGap(Following.nextGap(g, busy: true), busy: true);
    expect(g.inSeconds, 15, reason: 'capped');
    for (var i = 0; i < 20; i++) {
      g = Following.nextGap(g, busy: false);
    }
    expect(g.inSeconds, 3, reason: 'back to the minimum');
    Following.minGap = minG;
    Following.maxGap = maxG;
  });

  test('chips: posts in followed subreddits vs posts by followed users', () async {
    Following.budget = 10;
    await Following.fetchMore(src, now: t0);
    final all = await Db.load(src);
    followingKind.value = 1;
    expect(Following.applyKind(all, src).every((p) => ['aa', 'bb', 'cc'].contains(p.subreddit)), isTrue);
    followingKind.value = 2;
    final users = Following.applyKind(all, src);
    expect(users, isNotEmpty);
    expect(users.every((p) => p.author == 'ddd'), isTrue);
    followingKind.value = 0;
    expect(Following.applyKind(all, src).length, all.length);
  });

  group('fill-back window', () {
    final now = t0.millisecondsSinceEpoch ~/ 1000;
    int daysAgo(int d) => now - d * 86400;

    test('a round preloads 2 months of subreddits and 6 months of users, newest gap first; older on scroll', () async {
      Following.budget = 10;
      fake.times
        ..['r/aa'] = [for (final d in [1, 10, 30, 50, 70, 90, 110, 130]) daysAgo(d)]
        ..['r/bb'] = []
        ..['u/ddd'] = [for (final d in [1, 100, 150, 170, 200, 300, 400]) daysAgo(d)];
      await Following.fetchMore(src, now: t0);
      // After the newest pages: aa reaches back 30 days (window 60), ddd 150 days (window 180).
      // aa's gap starts later (newer), so it goes first; one page each reaches past the window.
      expect(fake.calls.skip(4), ['r/aa after=null before=${daysAgo(30)}', 'u/ddd after=null before=${daysAgo(150)}']);
      expect(Following.refreshing(src), isFalse, reason: 'both reach their window');
      expect(followingStatus.value, contains('scroll for older posts'));
      expect(await posts(), 6 + 6);

      // Scrolling to the end pages back past the window.
      fake.calls.clear();
      await Following.fetchMore(src, now: t0);
      expect(fake.calls, ['r/aa after=null before=${daysAgo(90)}', 'u/ddd after=null before=${daysAgo(300)}']);
      expect(await posts(), 8 + 7);
    });

    test('fill-back stops at the page cap for a busy subreddit; the refresher runs it on its own', () async {
      Following.budget = 1;
      Following.fillPages = 2;
      fake.times
        ..['r/aa'] = [for (var d = 1; d <= 50; d++) daysAgo(d)]
        ..['r/bb'] = []
        ..['u/ddd'] = [];
      FollowingRefresher.start(src);
      for (var i = 0; i < 100 && (FollowingRefresher.running(src) || followingStatus.value == null); i++) {
        await Future.delayed(const Duration(milliseconds: 20));
      }
      expect(FollowingRefresher.running(src), isFalse);
      expect(fake.calls.where((c) => c.startsWith('r/aa')).length, 1 + 2, reason: 'newest page + 2 fill pages');
      expect(await posts(), 9);
      expect(Following.refreshing(src), isFalse);
      Following.fillPages = 10;
    });
  });

  test('fill-back stops at the post cap per entry; scrolling still loads older posts', () async {
    Following.budget = 20;
    Following.fillPosts = 6;
    final now = t0.millisecondsSinceEpoch ~/ 1000;
    fake.times
      ..['r/aa'] = [for (var d = 1; d <= 20; d++) now - d * 86400]
      ..['r/bb'] = []
      ..['u/ddd'] = [];
    await Following.fetchMore(src, now: t0);
    expect(await posts(), 6, reason: 'newest page + 1 fill page, then the cap');
    expect(Following.refreshing(src), isFalse);
    await Following.fetchMore(src, now: t0);
    expect(await posts(), 9, reason: 'scroll pages back past the cap');
  });

  test('the refresher runs the whole round on its own', () async {
    Following.budget = 1;
    FollowingRefresher.start(src);
    // The status is set a moment before the refresher marks itself done: wait for both.
    for (var i = 0;
        i < 100 && (!(followingStatus.value ?? '').startsWith('All 4 checked') || FollowingRefresher.running(src));
        i++) {
      await Future.delayed(const Duration(milliseconds: 20));
    }
    expect(followingStatus.value, startsWith('All 4 checked'));
    expect(FollowingRefresher.running(src), isFalse);
  });

  test('entries removed from the list mid-round are skipped; the round keeps going', () async {
    Following.budget = 1;
    await Following.fetchMore(src, now: t0); // the round is planned with all 4; one is checked
    await FollowStore.remove(pid, const Follow(FollowKind.sub, 'bb'));
    await FollowStore.remove(pid, const Follow(FollowKind.user, 'ddd'));
    FollowingRefresher.start(src);
    for (var i = 0;
        i < 100 && (!(followingStatus.value ?? '').startsWith('All 2 checked') || FollowingRefresher.running(src));
        i++) {
      await Future.delayed(const Duration(milliseconds: 20));
    }
    expect(followingStatus.value, startsWith('All 2 checked'), reason: 'used to stop at the first removed entry');
    expect(fake.calls.where((c) => c.startsWith('r/bb') || c.startsWith('u/ddd')), isEmpty);
  });

  test('a background run continues the active profile round until done', () async {
    Following.budget = 1;
    await FollowStore.setActive(pid);
    expect(await BackgroundRefresh.run(), isTrue);
    expect(followingStatus.value, startsWith('All 4 checked'));
    expect(await posts(), greaterThan(0));
  });

  test('a background run refreshes the list chosen in Settings, not the one shown', () async {
    Following.budget = 1;
    final shown = await FollowStore.createProfile('Shown');
    await FollowStore.add(shown, parseFollowList('r/bb').follows);
    await FollowStore.setActive(shown);
    BackgroundRefresh.listId.value = pid;
    addTearDown(() => BackgroundRefresh.listId.value = null);
    expect(await BackgroundRefresh.listToRefresh(), pid);
    expect(await BackgroundRefresh.run(), isTrue);
    expect(await posts(), greaterThan(0));
    expect(await Db.load(followingKey(shown)), isEmpty, reason: 'the shown list is left to the app');
    // A chosen list that was deleted: back to the one shown.
    BackgroundRefresh.listId.value = 99999;
    expect(await BackgroundRefresh.listToRefresh(), shown);
  });

  test('filling back shows the most time it can still take', () async {
    Following.pageSize = 100;
    expect(Following.fillPagesLeft([(n: 0, pages: 0), (n: 450, pages: 2), (n: 0, pages: 9)]), 5 + 1 + 1);
    expect(Following.fillPagesLeft(const []), 0);

    Following.pageSize = 3;
    // Windows reaching back to 1970, so the fake posts are all inside them.
    Following.subWindow = Following.userWindow = const Duration(days: 365 * 60);
    addTearDown(() {
      Following.subWindow = const Duration(days: 60);
      Following.userWindow = const Duration(days: 180);
    });
    String? seen;
    for (var i = 0; i < 20; i++) {
      await Following.fetchMore(src, fromStart: i == 0, now: t0);
      final st = followingStatus.value ?? '';
      if (st.contains('adding older posts')) {
        seen = st;
        break;
      }
      if (!Following.refreshing(src)) break;
    }
    expect(seen, matches(RegExp(r'adding older posts: \d+ to go · up to ~\d+ min$')));
  });

  test('an entry that fails twice while the archive is busy gets one last try after a pause', () async {
    var busyFor = 2; // r/bb times out twice, then answers
    Following.fetchPage = (f, {after, before, limit = 100}) {
      if (f.label == 'r/bb' && busyFor-- > 0) throw Exception('Timeout. Maybe slow down a bit');
      return fake.page(f, after: after, before: before, limit: limit);
    };
    Following.budget = 50;
    await Following.fetchMore(src, fromStart: true, now: t0);
    expect(followingStatus.value, startsWith('All 4 checked'));
    expect(followingStatus.value, isNot(contains('failed')));
    expect((await Following.statesOf(pid))['r/bb']!.err, isNull);

    // Still busy on the last try: counted as failed, and no more tries this round.
    Following.debugReset();
    busyFor = 99;
    await Following.fetchMore(src, fromStart: true, now: t0.add(const Duration(days: 30)));
    expect(followingStatus.value, contains('1 failed'));
    expect(busyFor, 99 - 3);
  });

  test('a round checks the 30 pages you look at most first, then the longest unchecked', () {
    final list = [for (var i = 0; i < 40; i++) Follow(FollowKind.sub, 'sample_sub_$i')];
    Following.planRests(list, {for (var i = 0; i < 30; i++) list[i].key: 100.0 - i});
    final at = {for (var i = 0; i < 40; i++) list[i].key: 1000 - i}; // the later in the list, the longer unchecked
    final order = [...list]..sort((a, b) => Following.roundOrder(a, b, at[a.key]!, at[b.key]!));
    expect(order.take(30).every((f) => Following.favouriteKeys.contains(f.key)), isTrue);
    expect(order.first, list[29], reason: 'among the 30, the longest unchecked first');
    expect(order[30], list[39], reason: 'then the rest, longest unchecked first');
  });

  test('opening a followed page counts as its check: new posts join the list, nothing new keeps the rest', () async {
    await FollowStore.setActive(pid);
    for (var i = 0; i < 20 && (i == 0 || Following.refreshing(src)); i++) {
      await Following.fetchMore(src, fromStart: i == 0, now: t0);
    }
    var s = (await Following.statesOf(pid))['u/ddd']!;
    expect(s.newest, 99);
    // The page read its newest posts: one newer than the list had.
    final page = await fake.page(Follow(FollowKind.user, 'ddd'));
    final newer = Map<String, dynamic>.from(page.first)..['id'] = 'ddd_120'..['created_utc'] = 120;
    await Db.savePosts('deep:ddd', [for (final d in [newer, ...page]) Post.fromJson(d)!]);
    final t1 = t0.add(const Duration(hours: 3));
    expect(await Following.pageChecked('deep:ddd', now: t1), 1);
    s = (await Following.statesOf(pid))['u/ddd']!;
    expect((s.newest, s.quiet, s.at), (120, 0, t1.millisecondsSinceEpoch));
    expect((await Db.load(src)).any((p) => p.id == 'ddd_120'), isTrue);

    // Opened again with nothing new: only the last-check time moves.
    final t2 = t1.add(const Duration(hours: 1));
    expect(await Following.pageChecked('deep:ddd', now: t2), 0);
    s = (await Following.statesOf(pid))['u/ddd']!;
    expect((s.newest, s.quiet, s.at), (120, 0, t2.millisecondsSinceEpoch));
    expect(await Following.pageChecked('deep:someoneelse', now: t2), 0, reason: 'not followed');
  });

  test('the Top 30 chip shows posts from your most-viewed channels only', () async {
    await Following.loadSets(pid);
    final all = [
      for (final f in [Follow(FollowKind.sub, 'aa'), Follow(FollowKind.sub, 'bb'), Follow(FollowKind.user, 'ddd')])
        for (final d in await fake.page(f)) Post.fromJson(d)!
    ];
    Following.planRests(await FollowStore.follows(pid), {'r/aa': 5, 'u/ddd': 1});
    followingKind.value = 3;
    final shown = Following.applyKind(all, src);
    expect(shown.map((p) => p.subreddit == 'aa' || p.author == 'ddd').every((x) => x), isTrue);
    expect(shown.length, all.where((p) => p.subreddit != 'bb').length);
    followingKind.value = 0;
  });

  test('rest between checks is learned from how active an entry is', () {
    final now = t0.millisecondsSinceEpoch;
    int ago(Duration d) => (now - d.inMilliseconds) ~/ 1000;
    expect(Following.recheckAfter(FollowState(), now), const Duration(minutes: 30), reason: 'never seen: soon');
    expect(Following.recheckAfter(FollowState(newest: ago(const Duration(hours: 3))), now), const Duration(minutes: 30));
    expect(Following.recheckAfter(FollowState(newest: ago(const Duration(days: 3))), now), const Duration(hours: 2));
    expect(Following.recheckAfter(FollowState(newest: ago(const Duration(days: 20))), now), const Duration(hours: 12));
    expect(Following.recheckAfter(FollowState(newest: ago(const Duration(days: 40))), now), const Duration(days: 1));
    expect(Following.recheckAfter(FollowState(newest: ago(const Duration(days: 200))), now), const Duration(days: 7));
    expect(Following.recheckAfter(FollowState(newest: ago(const Duration(days: 400)), quiet: 9), now), const Duration(days: 14),
        reason: 'a long quiet streak never shortens the age rest');
    // An active entry that keeps coming back empty rests longer each time.
    final busy = ago(const Duration(hours: 1));
    expect(Following.recheckAfter(FollowState(newest: busy, quiet: 1), now), const Duration(hours: 1));
    expect(Following.recheckAfter(FollowState(newest: busy, quiet: 3), now), const Duration(hours: 4));
    expect(Following.recheckAfter(FollowState(newest: busy, quiet: 9), now), const Duration(hours: 12));
  });

  test('quiet entries fall due at the next 4 AM after their rest; active ones keep their own time', () {
    final at = DateTime(2026, 12, 10, 15, 30); // local time
    final now = at.millisecondsSinceEpoch;
    int ago(Duration d) => (now - d.inMilliseconds) ~/ 1000;
    expect(Following.nightAfter(DateTime(2026, 12, 11, 15, 30)), DateTime(2026, 12, 12, 4));
    expect(Following.nightAfter(DateTime(2026, 12, 11, 3, 59)), DateTime(2026, 12, 11, 4));
    expect(Following.nightAfter(DateTime(2026, 12, 11, 4)), DateTime(2026, 12, 11, 4));
    final quiet = FollowState(at: now, newest: ago(const Duration(days: 40)));
    expect(Following.nextCheck(quiet, now), DateTime(2026, 12, 12, 4), reason: 'a day of rest, then the next 4 AM');
    final old = FollowState(at: now, newest: ago(const Duration(days: 400)));
    expect(Following.nextCheck(old, now), DateTime(2026, 12, 25, 4), reason: 'two weeks, then the next 4 AM');
    final active = FollowState(at: now, newest: ago(const Duration(days: 3)));
    expect(Following.nextCheck(active, now), at.add(const Duration(hours: 2)), reason: 'not quiet: no waiting for the night');
    Following.nightHour.value = 23;
    expect(Following.nextCheck(quiet, now), DateTime(2026, 12, 11, 23), reason: 'the hour picked in Settings');
    expect(Following.hourLabel(0), '12 AM');
    expect(Following.hourLabel(4), '4 AM');
    expect(Following.hourLabel(12), '12 PM');
    expect(Following.hourLabel(23), '11 PM');
    Following.nightHour.value = 4;
  });

  test('opening the feed checks only entries that are due; a pull checks all but the just-checked', () async {
    Following.budget = 10;
    // Posts from t0 minus a few hours for aa, months-old for the rest.
    final recent = t0.millisecondsSinceEpoch ~/ 1000 - 3 * 3600;
    fake.times['r/aa'] = [recent, recent - 60];
    await Following.fetchMore(src, now: t0);
    Following.debugReset();
    fake.calls.clear();
    await Following.fetchMore(src, fromStart: true, now: t0.add(const Duration(minutes: 45)));
    expect(fake.calls.where((c) => c.contains('before=null')), ['r/aa after=$recent before=null'],
        reason: 'only the active subreddit is due after 45 minutes');
    Following.debugReset();
    fake.calls.clear();
    Following.forceFull(src);
    await Following.fetchMore(src, fromStart: true, now: t0.add(const Duration(minutes: 50)));
    expect(fake.calls.where((c) => c.contains('before=null')).length, 3, reason: 'aa was checked 5 minutes ago; the other 3 are checked');
  });

  test('checks that find nothing new add up and survive a restart', () async {
    final s = FollowState(newest: 5, quiet: 2);
    expect(FollowState.decode(s.encode()).quiet, 2);
    expect(FollowState.decode(FollowState().encode()).quiet, 0);
  });

  test('two at a time when the setting is on; back to one after a slow-down', () async {
    Following.budget = 10;
    var now = 0, peak = 0;
    Future<List<Map<String, dynamic>>> page(f, {int? after, int? before, int limit = 100}) async {
      now++;
      if (now > peak) peak = now;
      await Future<void>.delayed(const Duration(milliseconds: 20));
      now--;
      return fake.page(f, after: after, before: before, limit: limit);
    }

    Following.fetchPage = page;
    await Following.fetchMore(src, now: t0);
    expect(peak, 1, reason: 'one at a time by default');

    Following.debugReset();
    await Following.setTwoAtATime(true);
    peak = 0;
    Following.forceFull(src);
    await Following.fetchMore(src, fromStart: true, now: t0.add(const Duration(hours: 1)));
    expect(peak, 2);

    // The archive says slow down: one at a time again for a while.
    Following.debugReset();
    await Following.setTwoAtATime(true);
    Following.fetchPage = (f, {int? after, int? before, int limit = 100}) async => throw Exception('Timeout. Maybe slow down a bit');
    Following.forceFull(src);
    await Following.fetchMore(src, fromStart: true, now: t0.add(const Duration(hours: 2)));
    expect(Following.inFlight, 1);
    await Following.setTwoAtATime(false);
  });

  test('a long list rests longer so a round fits, except the 30 pages you look at most', () {
    final now = t0.millisecondsSinceEpoch;
    final busy = FollowState(newest: (now - const Duration(hours: 1).inMilliseconds) ~/ 1000);
    Following.minRest = () => const Duration(hours: 1);
    final list = [for (var i = 0; i < 318; i++) Follow(FollowKind.sub, 'sample_sub_$i')];
    final score = {for (var i = 0; i < 40; i++) list[i].key: 100.0 - i};
    Following.planRests(list, score);
    expect(Following.favouriteKeys, {for (var i = 0; i < 30; i++) list[i].key}, reason: 'the 30 highest scores');
    expect(Following.recheckAfter(busy, now, key: list[0].key), const Duration(hours: 1), reason: 'favourite: short rest');
    // 288 others share the 60 checks an hour the favourites leave: 288 min.
    expect(Following.recheckAfter(busy, now, key: list[35].key), const Duration(minutes: 288));
    expect(Following.recheckAfter(busy, now), const Duration(hours: 1), reason: 'no key: the plain floor');

    // Channels quiet for a month don't count: 70 active others share the 60 checks: 70 min.
    Following.planRests(list, score, quiet: {for (var i = 100; i < 318; i++) list[i].key});
    expect(Following.recheckAfter(busy, now, key: list[35].key), const Duration(minutes: 70));

    // A run every 30 minutes checks twice as many: 288 others share 150 checks: 116 min.
    Following.checksPerHour = () => 180;
    Following.planRests(list, score);
    expect(Following.recheckAfter(busy, now, key: list[35].key), const Duration(minutes: 116));
    Following.checksPerHour = () => 90;

    Following.planRests(list.take(40).toList(), const {}); // a short list, nothing viewed
    expect(Following.favouriteKeys, isEmpty);
    expect(Following.recheckAfter(busy, now, key: list[5].key), const Duration(hours: 1), reason: 'fits in an hour anyway');
    Following.minRest = () => Duration.zero;
    Following.planRests(const [], const {});
  });

  test('no channel is checked sooner than the background refresh interval', () {
    final now = t0.millisecondsSinceEpoch;
    final busy = FollowState(newest: (now - const Duration(hours: 1).inMilliseconds) ~/ 1000);
    Following.minRest = () => const Duration(hours: 1);
    expect(Following.recheckAfter(busy, now), const Duration(hours: 1), reason: 'active: 30 min, raised to the 1 h floor');
    expect(Following.recheckAfter(FollowState(newest: (now - const Duration(days: 40).inMilliseconds) ~/ 1000), now),
        const Duration(days: 1), reason: 'quiet channels still rest longer');
    Following.minRest = () => const Duration(hours: 4);
    expect(Following.recheckAfter(busy, now), const Duration(hours: 4));
    Following.minRest = () => Duration.zero;
  });

  group('mirror fallback', () {
    tearDown(() {
      ArchiveLag.reset();
      Following.mirrorGap = const Duration(seconds: 5);
      Following.mirrorSlow = const Duration(minutes: 1);
    });

    /// A mirror with posts of each page at [times] (created_utc), newest first, [size] per listing page; the
    /// next page starts after the post named in `after` (t3_<id>), like Redlib.
    Future<PublicPage> Function(Follow, String?) mirrorOf(Map<String, List<int>> times, List<String> asked, {int size = 3}) =>
        (f, after) async {
          asked.add('${f.label} after=$after');
          final ts = [...?times[f.label]]..sort((a, b) => b.compareTo(a));
          var from = 0;
          if (after != null) from = ts.indexWhere((t) => 't3_m${f.name}_$t' == after) + 1;
          final page = ts.skip(from).take(size).toList();
          return PublicPage([
            for (final t in page)
              {'id': 'm${f.name}_$t', 'title': 't', 'subreddit': f.kind == FollowKind.sub ? f.name : 'any',
                'author': f.kind == FollowKind.user ? f.name : 'a', 'permalink': '/r/x/comments/m${f.name}_$t/', 'created_utc': t,
                'url': 'https://i.redd.it/m${f.name}$t.jpg', 'post_hint': 'image'}
          ], from + size < ts.length && page.isNotEmpty ? 't3_m${f.name}_${page.last}' : null, 'red.example');
        };

    test('goes back page by page until it reaches the archive, and next time carries on where it stopped', () async {
      Following.mirrorGap = Duration.zero;
      ArchiveLag.behind.value = const Duration(hours: 26);
      Following.budget = 100;
      while (await Following.fetchMore(src, now: t0) >= 0 && Following.refreshing(src)) {}
      // r/aa's newest archive post is 100. The mirror has 30 newer ones (101-130), 3 per page: more than a pass
      // reads (mirrorDepth pages).
      final aa = [for (var t = 101; t <= 130; t++) t, 100, 90];
      final asked = <String>[];
      Following.mirrorPage = mirrorOf({'r/aa': aa}, asked);
      await Following.mirrorTop(src, now: t0);
      final first = asked.where((a) => a.startsWith('r/aa')).toList();
      expect(first.length, Following.mirrorDepth, reason: 'a deep gap is read back mirrorDepth pages a pass');
      expect(first.first, 'r/aa after=null');
      expect(first[1], 'r/aa after=t3_maa_128');
      final saved = {for (final p in await Db.load(src)) p.id};
      expect(saved, containsAll(['maa_130', 'maa_113']));
      expect(saved, isNot(contains('maa_112')));

      // Two newer posts later: the next pass reads the top page, joins what it read before, and carries on below
      // it (after 113) until it reaches the archive's 100.
      aa.addAll([131, 132]);
      asked.clear();
      await Following.mirrorTop(src, now: t0.add(const Duration(hours: 1)));
      final second = asked.where((a) => a.startsWith('r/aa')).toList();
      expect(second.first, 'r/aa after=null');
      expect(second[1], 'r/aa after=t3_maa_113', reason: 'skips what the first pass already read');
      final all = {for (final p in await Db.load(src)) p.id};
      expect(all, containsAll([for (var t = 101; t <= 132; t++) 'maa_$t']), reason: 'no gap left above the archive');

      // A third pass: one request, since everything down to the archive is read.
      asked.clear();
      await Following.mirrorTop(src, now: t0.add(const Duration(hours: 2)));
      expect(asked.where((a) => a.startsWith('r/aa')), ['r/aa after=null']);
    });

    test('too many requests: waits, asks more slowly, and stops at the time limit', () async {
      Following.mirrorGap = const Duration(milliseconds: 1);
      Following.mirrorSlow = Duration.zero;
      ArchiveLag.behind.value = const Duration(hours: 26);
      final asked = <String>[];
      Following.mirrorPage = (f, after) async {
        asked.add(f.label);
        throw PublicFail('all instances failed', 'red.example: rate-limited (HTTP 429)');
      };
      await Following.mirrorTop(src, now: t0);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      var m = (await PaceLog.all()).lastWhere((e) => e.kind == 'mirror');
      expect(m.note, contains('slowed=${Following.mirrorGiveUp}'));

      asked.clear();
      Following.mirrorPage = mirrorOf({'r/aa': [500, 400]}, asked);
      await Following.mirrorTop(src, now: t0.add(const Duration(hours: 1)), until: DateTime.now().subtract(const Duration(seconds: 1)));
      expect(asked, isEmpty, reason: 'past the time limit: nothing asked');
      expect(followingStatus.value, contains('checked 1 of your top'));
      var calls = 0;
      await Following.mirrorTop(src, now: t0.add(const Duration(hours: 2)), keepGoing: () async => calls++ < 2);
      expect(asked.length, 1, reason: 'stops when told to (Hobees was opened)');
      await Future<void>.delayed(const Duration(milliseconds: 50));
      m = (await PaceLog.all()).lastWhere((e) => e.kind == 'mirror');
      expect(m.note, contains('stopped=true'));
    });

    test('stops at once when your own instance\'s SecuRDP link is down', () async {
      Following.mirrorGap = Duration.zero;
      ArchiveLag.behind.value = const Duration(hours: 26);
      final asked = <String>[];
      Following.mirrorPage = (f, after) async {
        asked.add(f.label);
        throw PublicFail(Redlib.notConnected, '127.0.0.1: Connection refused');
      };
      await Following.mirrorTop(src, now: t0);
      expect(asked, hasLength(1), reason: 'no point asking the others through a closed tunnel');
      expect(followingStatus.value, contains('Secure path not connected'));
      await Future<void>.delayed(const Duration(milliseconds: 50));
      final m = (await PaceLog.all()).lastWhere((e) => e.kind == 'mirror');
      expect(m.note, contains('down=true'));
      expect(m.note, contains('gave_up=false'));
    });

    test('your own Redlib also takes the other pages in turns, or all of them; public instances only the top', () async {
      Following.mirrorGap = Duration.zero;
      Following.mirrorMax = 1;
      Following.mirrorSlice = 2;
      addTearDown(() {
        Following.mirrorMax = Following.favourites;
        Following.mirrorSlice = 40;
        RedlibConfig.preferred.value = RedlibConfig.defaults.first;
        RedlibConfig.keepFresh.value = KeepFresh.rotation;
      });
      ArchiveLag.behind.value = const Duration(hours: 26);
      final asked = <String>[];
      Following.mirrorPage = (f, after) async {
        asked.add(f.key);
        return PublicPage([], null, 'red.example');
      };
      Future<List<String>> pass(int h) async {
        asked.clear();
        await Following.mirrorTop(src, now: t0.add(Duration(hours: h)));
        return [...asked];
      }

      // A public instance: the top page only, whatever Keep fresh says.
      expect(await pass(0), hasLength(1));
      final top = asked.single;

      // Your own instance, rotation: the top page, then 2 of the other 3 a pass, carrying on where it stopped.
      RedlibConfig.preferred.value = 'http://127.0.0.1:8081';
      final first = await pass(1);
      expect(first, hasLength(3));
      expect(first.first, top);
      final second = await pass(2);
      expect(second.first, top);
      final others = {...first.skip(1), ...second.skip(1)}..remove(top);
      expect(others, hasLength(3), reason: 'two passes cover all the other pages');
      expect(second[1], isNot(first[1]), reason: 'the next pass starts where the last one stopped');
      expect(followingStatus.value, contains('and 2 more through your Redlib'));
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect((await PaceLog.all()).lastWhere((e) => e.kind == 'mirror').note, contains('rest=2'));

      RedlibConfig.keepFresh.value = KeepFresh.all;
      expect(await pass(3), hasLength(4), reason: 'all pages: the whole list');
      RedlibConfig.keepFresh.value = KeepFresh.favourites;
      expect(await pass(4), [top]);
    });

    test('catch up once: every page in one pass without the 30-minute wait, then back to Keep fresh', () async {
      Following.mirrorGap = Duration.zero;
      Following.mirrorMax = 1;
      Following.mirrorSlice = 2;
      addTearDown(() {
        Following.mirrorMax = Following.favourites;
        Following.mirrorSlice = 40;
        RedlibConfig.preferred.value = RedlibConfig.defaults.first;
        RedlibConfig.catchUpOnce.value = false;
      });
      ArchiveLag.behind.value = const Duration(hours: 26);
      RedlibConfig.preferred.value = 'http://127.0.0.1:8081';
      final asked = <String>[];
      Following.mirrorPage = (f, after) async {
        asked.add(f.key);
        return PublicPage([], null, 'red.example');
      };
      await RedlibConfig.setCatchUpOnce(true);
      expect(Following.mirrorWanted(src, now: t0), isTrue);

      // Cut short after its first request (Hobees was opened): it stays waiting, and doesn't wait 30 minutes.
      var calls = 0;
      await Following.mirrorTop(src, now: t0, keepGoing: () async => calls++ < 2);
      expect(asked, hasLength(1));
      expect(RedlibConfig.catchUpOnce.value, isTrue);
      expect(Following.mirrorWanted(src, now: t0.add(const Duration(minutes: 1))), isTrue, reason: 'no 30-minute wait');

      // The next pass asks every page, then the catch-up is done.
      asked.clear();
      await Following.mirrorTop(src, now: t0.add(const Duration(minutes: 1)));
      expect(asked, hasLength(4), reason: 'the whole list, though Keep fresh is Rotation');
      expect(RedlibConfig.catchUpOnce.value, isFalse);
      expect((await SharedPreferences.getInstance()).getBool('redlibCatchUpOnce'), isFalse, reason: 'saved, for the background task too');
      expect(followingStatus.value, contains('caught up: checked all 4 pages'));
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect((await PaceLog.all()).lastWhere((e) => e.kind == 'mirror').note, contains('once=true'));
      expect(Following.mirrorWanted(src, now: t0.add(const Duration(minutes: 2))), isFalse, reason: 'the 30-minute wait is back');

      // Back to Rotation: the top page and 2 others.
      asked.clear();
      await Following.mirrorTop(src, now: t0.add(const Duration(hours: 1)));
      expect(asked, hasLength(3));
    });

    test('leaving the screen ends the app\'s Redlib pass at once; it goes on afterwards unless a background run did it', () async {
      Following.mirrorGap = const Duration(seconds: 30); // the wait it must not sit out
      addTearDown(() => AppActive.set(true));
      ArchiveLag.behind.value = const Duration(hours: 26);
      var calls = 0;
      Following.mirrorPage = (f, after) async {
        calls++;
        Future<void>.delayed(const Duration(milliseconds: 20), () => AppActive.set(false));
        return PublicPage([], null, 'red.example');
      };
      final before = (await Db.cursor('mirror_at|$src')).$1;
      final sw = Stopwatch()..start();
      await Following.mirrorTop(src, now: t0);
      expect(sw.elapsed, lessThan(const Duration(seconds: 10)));
      expect(calls, 1);
      expect(Following.leftMidPass, isTrue);
      expect(await Following.appPassRunning(src), isFalse, reason: 'free for the background run');
      expect((await Db.cursor('mirror_at|$src')).$1, before, reason: 'not a whole pass');
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect((await PaceLog.all()).lastWhere((e) => e.kind == 'mirror').note, contains('yielded=left_app'));

      // Off screen it asks nothing at all.
      await Following.mirrorTop(src, now: t0, resume: true);
      expect(calls, 1);

      AppActive.set(true);
      expect(await Following.mirrorStillWanted(src), isTrue);
      final asked = <String>[];
      Following.mirrorGap = Duration.zero;
      Following.mirrorPage = (f, after) async {
        asked.add(f.key);
        return PublicPage([], null, 'red.example');
      };
      await Following.mirrorTop(src, now: t0, resume: true);
      final rest = [...asked];
      asked.clear();
      await Following.mirrorTop(src, now: t0);
      expect(asked, hasLength(rest.length + 1), reason: 'going on skipped the page read before leaving');
      await Db.setCursor('mirror_at|$src', before);
      Following.debugReset(); // as in the background run's own process: only what is saved counts
      Following.mirrorGap = Duration.zero;
      PaceLog.inBackgroundTask = true;
      addTearDown(() => PaceLog.inBackgroundTask = false);
      await Following.mirrorTop(src, now: t0); // a background run's whole pass
      PaceLog.inBackgroundTask = false;
      expect(await Following.mirrorStillWanted(src), isFalse);
    });

    test('back after a background run finished the update: the line says so, and its success keeps its time', () async {
      Following.mirrorGap = const Duration(milliseconds: 1);
      ArchiveConfig.enabled.value = {};
      addTearDown(() {
        ArchiveConfig.enabled.value = {ArchiveProvider.arcticShift};
        AppActive.set(true);
      });
      Future<void> until(bool Function() ok) async {
        for (var i = 0; i < 200 && !ok(); i++) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        expect(ok(), isTrue);
      }

      var asked = 0;
      Following.mirrorPage = (f, after) async {
        if (++asked == 2) AppActive.set(false); // you press Home
        return PublicPage([], null, 'red.example');
      };
      Following.leftMidPass = false;
      FollowingRefresher.start(src, fromStart: true);
      await until(() => Following.leftMidPass && (followingStatus.value ?? '').contains('checked'));
      // The background run reads the rest and records its success.
      final done = DateTime.now().subtract(const Duration(hours: 1));
      await Db.setCursor('mirror_unfinished|$src', '0');
      await PageCheck.success(src, now: done);
      AppActive.set(true);
      await until(() => !FollowingRefresher.running(src));
      expect(asked, 2, reason: 'nothing left to ask');
      expect(followingStatus.value, 'Arctic Shift is off · finished in the background');
      expect((await PageCheck.read(src)).ok, done.millisecondsSinceEpoch);
    });

    test('opening the list again joins the running update; a pull-down or an edited list starts over', () async {
      Following.mirrorGap = const Duration(milliseconds: 1);
      ArchiveConfig.enabled.value = {};
      var hold = Completer<void>();
      addTearDown(() {
        if (!hold.isCompleted) hold.complete();
        ArchiveConfig.enabled.value = {ArchiveProvider.arcticShift};
      });
      final asked = <String>[];
      Following.mirrorPage = (f, after) async {
        asked.add(f.key);
        if (asked.length > 1) await hold.future; // the second page is still loading
        return PublicPage([], null, 'red.example');
      };
      Future<void> until(bool Function() ok) async {
        for (var i = 0; i < 200 && !ok(); i++) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        expect(ok(), isTrue);
      }

      FollowingRefresher.start(src, fromStart: true);
      await until(() => asked.length == 2);
      FollowingRefresher.start(src, fromStart: true); // back from another page
      hold.complete();
      await until(() => !FollowingRefresher.running(src));
      expect(asked, hasLength(4));
      expect(asked.toSet(), hasLength(4), reason: 'no page was asked twice');

      // A pull-down asks every page again, and so does a list that was edited meanwhile.
      asked.clear();
      hold = Completer<void>();
      Following.forceFull(src);
      FollowingRefresher.start(src, fromStart: true);
      await until(() => asked.length == 2);
      await FollowStore.add(pid, parseFollowList('r/ee').follows);
      FollowingRefresher.start(src, fromStart: true);
      hold.complete();
      await until(() => !FollowingRefresher.running(src));
      expect(asked, contains('r/ee'));
    });

    test('the pass waits while a page you opened loads, then goes on from its place', () async {
      Following.mirrorGap = Duration.zero;
      final poll = PageLoad.poll;
      PageLoad.poll = const Duration(milliseconds: 10);
      addTearDown(() {
        PageLoad.poll = poll;
        PageLoad.reset();
      });
      final page = Completer<void>();
      Future<void>? load;
      final asked = <String>[];
      Following.mirrorPage = (f, after) async {
        asked.add(f.key);
        if (asked.length == 2) load = PageLoad.run(() => page.future, source: 'deep:sample_user1'); // you open a page
        return PublicPage([], null, 'red.example');
      };
      final pass = Following.mirrorTop(src, now: t0);
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(asked, hasLength(2), reason: 'nothing is asked while the page loads');
      page.complete();
      await load;
      PageLoad.reset(); // without the few seconds it waits for the page's next batch
      await pass;
      expect(asked, hasLength(4));
      expect(asked.toSet(), hasLength(4), reason: 'it went on, no page twice');
    });

    test('a pass the app left unfinished is taken over at once, also right after a whole one', () async {
      Following.mirrorGap = Duration.zero;
      ArchiveConfig.enabled.value = {};
      addTearDown(() {
        ArchiveConfig.enabled.value = {ArchiveProvider.arcticShift};
        AppActive.set(true);
      });
      Following.mirrorPage = (f, after) async => PublicPage([], null, 'red.example');
      Future<bool> due(DateTime now) async {
        Following.debugReset(); // a background run: only what is saved counts
        while (await Following.fetchMore(src, fromStart: true, now: now) >= 0 && Following.refreshing(src)) {}
        return Following.takeMirrorTurn(src);
      }

      await Following.mirrorTop(src, now: t0);
      expect(await due(t0.add(const Duration(minutes: 5))), isFalse, reason: 'a whole pass 5 minutes ago is enough');
      Following.mirrorPage = (f, after) async {
        AppActive.set(false);
        return PublicPage([], null, 'red.example');
      };
      await Following.mirrorTop(src, now: t0.add(const Duration(minutes: 6)));
      expect(Following.leftMidPass, isTrue);
      expect(await due(t0.add(const Duration(minutes: 7))), isTrue);
    });

    test('a background run leaves your Redlib to the app\'s pass, and stops once the app has caught up', () async {
      Following.mirrorGap = const Duration(milliseconds: 1);
      addTearDown(() {
        PaceLog.inBackgroundTask = false;
        RedlibConfig.preferred.value = RedlibConfig.defaults.first;
        RedlibConfig.catchUpOnce.value = false;
      });
      ArchiveLag.behind.value = const Duration(hours: 26);
      RedlibConfig.preferred.value = 'http://127.0.0.1:8081';
      final marked = <bool>[];
      var calls = 0;
      Following.mirrorPage = (f, after) async {
        calls++;
        marked.add(await Following.appPassRunning(src));
        return PublicPage([], null, 'red.example');
      };
      Future<String> note() async {
        await Future<void>.delayed(const Duration(milliseconds: 50));
        return (await PaceLog.all()).lastWhere((e) => e.kind == 'mirror').note;
      }

      // The app's pass marks itself running while it asks, and clears the mark when done.
      await Following.mirrorTop(src, now: t0);
      expect(marked, isNotEmpty);
      expect(marked, everyElement(isTrue));
      expect(await Following.appPassRunning(src), isFalse);

      // A background run while the app's pass runs asks nothing.
      PaceLog.inBackgroundTask = true;
      final sp = await SharedPreferences.getInstance();
      await sp.setInt('mirrorRunning|$src', DateTime.now().millisecondsSinceEpoch);
      calls = 0;
      expect(await Following.mirrorTop(src, now: t0.add(const Duration(hours: 1))), 0);
      expect(calls, 0);
      expect(await note(), 'skipped=app_pass');

      // A mark the app never cleared (Hobees closed mid-pass) runs out.
      await sp.setInt('mirrorRunning|$src', DateTime.now().subtract(Following.appPassFresh).millisecondsSinceEpoch);
      await Following.mirrorTop(src, now: t0.add(const Duration(hours: 2)));
      expect(calls, greaterThan(0));

      // Catch up once in the background stops as soon as the app has finished it.
      await RedlibConfig.setCatchUpOnce(true);
      calls = 0;
      Following.mirrorPage = (f, after) async {
        if (++calls == 2) await RedlibConfig.setCatchUpOnce(false);
        return PublicPage([], null, 'red.example');
      };
      await Following.mirrorTop(src, now: t0.add(const Duration(hours: 3)));
      expect(calls, 2);
      expect(await note(), contains('yielded=caught_up_elsewhere'));
    });

    test('catch up once goes at the fast pace when Fast catch-up is on, even after a caught-up pass', () async {
      Following.mirrorGap = const Duration(milliseconds: 2); // your own instance: 4 ms
      Following.mirrorFastGap = const Duration(milliseconds: 1);
      addTearDown(() {
        Following.mirrorFastGap = const Duration(seconds: 3);
        RedlibConfig.preferred.value = RedlibConfig.defaults.first;
        RedlibConfig.fastCatchUp.value = false;
        RedlibConfig.catchUpOnce.value = false;
      });
      ArchiveLag.behind.value = const Duration(hours: 26);
      RedlibConfig.preferred.value = 'http://127.0.0.1:8081';
      RedlibConfig.fastCatchUp.value = true;
      Following.mirrorPage = (f, after) async => PublicPage([], null, 'red.example');
      await Db.setCursor('mirror_caught|$src', '1'); // the last pass found everything caught up
      Future<String> pass(int h) async {
        await Following.mirrorTop(src, now: t0.add(Duration(hours: h)));
        await Future<void>.delayed(const Duration(milliseconds: 50));
        return (await PaceLog.all()).lastWhere((e) => e.kind == 'mirror').note;
      }

      expect(await pass(0), contains('gap_ms=4;'), reason: 'caught up: the normal pace');
      await RedlibConfig.setCatchUpOnce(true);
      expect(await pass(1), contains('gap_ms=1;'), reason: 'catch up once: fast');
      RedlibConfig.fastCatchUp.value = false;
      await RedlibConfig.setCatchUpOnce(true);
      expect(await pass(2), contains('gap_ms=4;'), reason: 'Fast catch-up off: catch up once at the normal pace');
    });

    test('fast catch-up: 3 s while catching up, 10 s once caught up, and off at the first rate limit', () async {
      Following.mirrorGap = const Duration(milliseconds: 2); // your own instance: 4 ms
      Following.mirrorFastGap = const Duration(milliseconds: 1);
      Following.mirrorSlow = Duration.zero;
      addTearDown(() {
        Following.mirrorFastGap = const Duration(seconds: 3);
        RedlibConfig.preferred.value = RedlibConfig.defaults.first;
        RedlibConfig.fastCatchUp.value = false;
      });
      ArchiveLag.behind.value = const Duration(hours: 26);
      RedlibConfig.preferred.value = 'http://127.0.0.1:8081';
      RedlibConfig.fastCatchUp.value = true;
      Future<String> pass(int h) async {
        await Following.mirrorTop(src, now: t0.add(Duration(hours: h)));
        await Future<void>.delayed(const Duration(milliseconds: 50));
        return (await PaceLog.all()).lastWhere((e) => e.kind == 'mirror').note;
      }

      // Rate-limited while going fast: back to the normal pace, and the switch turns itself off.
      var calls = 0;
      Following.mirrorPage = (f, after) async {
        if (calls++ == 0) throw PublicFail('all instances failed', '127.0.0.1: rate-limited (HTTP 429)');
        return PublicPage([], null, 'red.example');
      };
      var m = await pass(0);
      expect(m, contains('gap_ms=1;'));
      expect(m, contains('fast_off=true'));
      expect(RedlibConfig.fastCatchUp.value, isFalse);
      expect(followingStatus.value, contains('Fast catch-up turned off'));
      expect((await SharedPreferences.getInstance()).getBool('redlibFastCatchUp'), isFalse, reason: 'saved, for the background task too');

      // Turned on again: fast until a pass finds every favourite caught up (one listing page each), then normal.
      RedlibConfig.fastCatchUp.value = true;
      final asked = <String>[];
      final times = <String, List<int>>{};
      for (final f in await FollowStore.follows(pid)) {
        times[f.label] = [for (var t = 9000; t < 9010; t++) t]; // more than one page (3 a page) above the archive
      }
      Following.mirrorPage = mirrorOf(times, asked);
      m = await pass(1);
      expect(m, contains('gap_ms=1;'), reason: 'a rate-limited pass doesn\'t count as caught up');
      m = await pass(2);
      expect(m, contains('gap_ms=1;'), reason: 'the last pass had to go back a few pages: still catching up');
      m = await pass(3);
      expect(m, contains('gap_ms=4;'), reason: 'caught up: the normal pace');
      expect(m, contains('fast_off=false'));
      expect(RedlibConfig.fastCatchUp.value, isTrue);
    });

    test('background runs go at 5 s once caught up when Fast catch-up is on, so their 8 minutes fit every page', () async {
      Following.mirrorGap = const Duration(milliseconds: 2); // 5 s; your own instance's normal pace: 4 ms (10 s)
      Following.mirrorFastGap = const Duration(milliseconds: 1);
      Following.mirrorSlow = Duration.zero;
      addTearDown(() {
        PaceLog.inBackgroundTask = false;
        Following.mirrorFastGap = const Duration(seconds: 3);
        RedlibConfig.preferred.value = RedlibConfig.defaults.first;
        RedlibConfig.fastCatchUp.value = false;
      });
      ArchiveLag.behind.value = const Duration(hours: 26);
      RedlibConfig.preferred.value = 'http://127.0.0.1:8081';
      Following.mirrorPage = (f, after) async => PublicPage([], null, 'red.example');
      Future<String> pass(int h, {required bool bg, required bool fastOn}) async {
        PaceLog.inBackgroundTask = bg;
        RedlibConfig.fastCatchUp.value = fastOn;
        await Db.setCursor('mirror_caught|$src', '1');
        await Following.mirrorTop(src, now: t0.add(Duration(hours: h)));
        await Future<void>.delayed(const Duration(milliseconds: 50));
        return (await PaceLog.all()).lastWhere((e) => e.kind == 'mirror').note;
      }

      expect(await pass(0, bg: true, fastOn: true), contains('gap_ms=2;'));
      expect(await pass(1, bg: false, fastOn: true), contains('gap_ms=4;'), reason: 'the open app keeps the normal pace');
      expect(await pass(2, bg: true, fastOn: false), contains('gap_ms=4;'), reason: 'Fast catch-up off means 10 s everywhere');

      // A rate limit in the background turns Fast catch-up off there too.
      var calls = 0;
      Following.mirrorPage = (f, after) async {
        if (calls++ == 0) throw PublicFail('all instances failed', '127.0.0.1: rate-limited (HTTP 429)');
        return PublicPage([], null, 'red.example');
      };
      expect(await pass(3, bg: true, fastOn: true), contains('fast_off=true'));
      expect(RedlibConfig.fastCatchUp.value, isFalse);
    });

    test('a background run does the mirror pass too, and the 30-minute wait holds across runs', () async {
      Following.budget = 1;
      Following.mirrorGap = Duration.zero;
      ArchiveLag.behind.value = const Duration(hours: 26);
      await FollowStore.setActive(pid);
      final asked = <String>[];
      Following.mirrorPage = mirrorOf({'r/aa': [9000, 8000], 'r/bb': [9001]}, asked);
      expect(await BackgroundRefresh.run(), isTrue);
      expect(asked, isNotEmpty);
      expect({for (final p in await Db.load(src)) p.id}, containsAll(['maa_9000', 'mbb_9001']));
      // A new background run is a new isolate: only the saved time of the last pass is left.
      Following.debugReset();
      asked.clear();
      expect(await BackgroundRefresh.run(), isTrue);
      expect(asked, isEmpty, reason: 'the last pass was just now');
    });

    test('a pass told to stop before its first request doesn\'t count, so it doesn\'t hold off the next one', () async {
      ArchiveLag.behind.value = const Duration(hours: 26);
      final asked = <String>[];
      Following.mirrorPage = mirrorOf({'r/aa': [9000]}, asked);
      expect(await Following.mirrorTop(src, now: t0, keepGoing: () async => false), 0);
      expect(asked, isEmpty);
      expect(Following.mirrorWanted(src, now: t0.add(const Duration(minutes: 1))), isTrue);
      Following.debugReset(); // a new isolate: only the saved time is left
      await Following.fetchMore(src, now: t0); // loads it at the round end
      expect(Following.mirrorWanted(src, now: t0.add(const Duration(minutes: 1))), isTrue, reason: 'nothing saved either');
    });

    test('a pass cut short after a page doesn\'t start the 30-minute wait; a pull-down skips the wait', () async {
      ArchiveLag.behind.value = const Duration(hours: 26);
      Following.mirrorGap = Duration.zero;
      final asked = <String>[];
      Following.mirrorPage = mirrorOf({'r/aa': [9000]}, asked);
      var calls = 0;
      await Following.mirrorTop(src, now: t0, keepGoing: () async => calls++ < 2);
      expect(asked, hasLength(1), reason: 'read one page, then Hobees was opened');
      expect(Following.mirrorWanted(src, now: t0.add(const Duration(minutes: 1))), isTrue, reason: 'cut short: no wait');
      Following.debugReset(); // a new isolate: only the saved time is left
      await Following.fetchMore(src, now: t0);
      expect(Following.mirrorWanted(src, now: t0.add(const Duration(minutes: 1))), isTrue, reason: 'nothing saved either');

      await Following.mirrorTop(src, now: t0.add(const Duration(minutes: 2)));
      expect(Following.mirrorWanted(src, now: t0.add(const Duration(minutes: 3))), isFalse, reason: 'a whole pass starts the wait');
      expect(Following.mirrorWanted(src, now: t0.add(const Duration(minutes: 3)), force: true), isTrue, reason: 'you pulled down');
    });

    test('only while the archive is behind, Redlib is on, and not again within 30 minutes', () {
      expect(Following.mirrorWanted(src, now: t0), isFalse, reason: 'archive delay unknown');
      ArchiveLag.behind.value = const Duration(hours: 1);
      expect(Following.mirrorWanted(src, now: t0), isFalse, reason: 'an hour behind is normal');
      ArchiveLag.behind.value = const Duration(hours: 26);
      expect(Following.mirrorWanted(src, now: t0), isTrue);
      RedlibConfig.enabled.value = false;
      expect(Following.mirrorWanted(src, now: t0), isFalse);
      RedlibConfig.enabled.value = true;
    });

    test('asks the top pages one at a time, saves their newest posts, and gives up after 3 refusals', () async {
      Following.mirrorGap = Duration.zero;
      ArchiveLag.behind.value = const Duration(hours: 26);
      final asked = <String>[];
      Following.mirrorPage = (f, after) async {
        asked.add(f.label);
        return PublicPage([
          {'id': 'm_${f.name}', 'title': 't', 'subreddit': f.kind == FollowKind.sub ? f.name : 'any', 'author': f.kind == FollowKind.user ? f.name : 'a',
            'permalink': '/r/x/comments/m_${f.name}/', 'created_utc': 500, 'url': 'https://i.redd.it/m${f.name}.jpg', 'post_hint': 'image'}
        ], null, 'red.example');
      };
      final n = await Following.mirrorTop(src, now: t0);
      expect(asked.length, 4, reason: 'every entry of a small list counts as top');
      expect(n, 4);
      expect((await Db.load(src)).where((p) => p.id.startsWith('m_')).length, 4);
      expect(Following.mirrorWanted(src, now: t0.add(const Duration(minutes: 10))), isFalse, reason: 'just asked');

      asked.clear();
      Following.mirrorPage = (f, after) async {
        asked.add(f.label);
        throw PublicFail('all instances failed', 'red.example: empty page\nredlib.example: bot check page');
      };
      await Following.mirrorTop(src, now: t0.add(const Duration(hours: 1)));
      expect(asked.length, Following.mirrorGiveUp);
      expect(followingStatus.value, contains('refused'));
      await Future<void>.delayed(const Duration(milliseconds: 50));
      final m = (await PaceLog.all()).lastWhere((e) => e.kind == 'mirror');
      expect(m.note, contains('gave_up=true;why=red.example: empty page | redlib.example: bot check page'),
          reason: 'the pace log says why the mirror failed');
    });
  });
}
