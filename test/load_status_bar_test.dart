import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter_test/flutter_test.dart';
import 'package:hobee/app_active.dart';
import 'package:hobee/db.dart';
import 'package:hobee/filters.dart';
import 'package:hobee/following.dart';
import 'package:hobee/gallery.dart';
import 'package:hobee/load_status_bar.dart';
import 'package:hobee/models.dart';
import 'package:hobee/page_check.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

Post post(String id, int t) => Post.fromJson({
      'id': id, 'title': 't', 'subreddit': 'sample_sub', 'author': 'sample_user', 'permalink': '/p', 'created_utc': t,
      'url': 'https://i.redd.it/$id.jpg', 'post_hint': 'image',
    })!;

void main() {
  const src = 'sr:sample_sub_bar';

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    SharedPreferences.setMockInitialValues({});
  });

  setUp(() async {
    PageLoad.reset();
    await (await Db.db).delete('posts');
  });

  test('the bar text: what it is doing, then done with newer and older counts', () {
    final now = DateTime.utc(2026, 12, 17, 12);
    final twoH = now.subtract(const Duration(hours: 2)).millisecondsSinceEpoch ~/ 1000;
    expect(loadStatusLine(following: false, busy: true, newer: 0, older: 0), 'Loading posts… · +0 newer · +0 older');
    expect(loadStatusLine(following: true, busy: true, followingLine: 'Checking for newer posts: 246 of 319 · ~4 min left', newer: 3, older: 85),
        'Checking for newer posts: 246 of 319 · ~4 min left · +3 newer · +85 older');
    expect(loadStatusLine(following: true, busy: false, newer: 3, older: 85, newest: twoH, now: now),
        'Done · +3 newer · +85 older · newest 2h ago');
    expect(loadStatusLine(following: false, busy: false, newer: 0, older: 12, newest: twoH, now: now), 'Done · +0 newer · +12 older',
        reason: 'no age when nothing newer came in');
    expect(loadStatusLine(following: true, busy: false, followingLine: 'Update stopped (timed out) · pull down to retry', newer: 0, older: 0),
        startsWith('Update stopped'));
    // A mirror pass cut off by your SecuRDP link keeps its reason up, not "Done".
    expect(loadStatusLine(following: true, busy: false, followingLine: 'Archive is behind · Secure path not connected · open SecuRDP', newer: 2, older: 549),
        'Archive is behind · Secure path not connected · open SecuRDP · +2 newer · +549 older');
    expect(stoppedLine('Archive is behind · SecuRDP refused the key (Settings → Redlib)'), isTrue);
    expect(stoppedLine('Archive is behind · checked your top 30 through a Redlib mirror'), isFalse);
    expect(stoppedLine(null), isFalse);
    expect(stoppedLine('Archive is behind · checked your top 30 and 40 more through your Redlib · rate-limited: Fast catch-up turned off, back to 10 s'), isTrue);
    expect(stoppedLine('Arctic Shift is down (HTTP 530) · 320 pages wait for it, checked first on the next refresh'), isTrue);
  });

  test('the top bar gets a shorter line', () {
    expect(compactStatus('Checking for newer posts: 246 of 319 · 2 failed · ~4 min left · +3 newer · +85 older'),
        'Checking 246/319 · 2 failed · ~4 min · +3 newer · +85 older');
    expect(compactStatus('All 319 checked · 2 failed · adding older posts: 108 to go · up to ~25 min · +0 newer · +9 older'),
        'Adding older: 108 to go · 2 failed · ≤25 min · +0 newer · +9 older');
    expect(compactStatus('All 319 checked · adding older posts: 7 to go · up to ~2 min'), 'Adding older: 7 to go · ≤2 min');
    expect(compactStatus('Done · +1 newer · +0 older'), 'Done · +1 newer · +0 older');
  });

  test('the new posts pill says how fresh the newest one is', () {
    final now = DateTime.utc(2026, 12, 17, 12);
    final twoH = now.subtract(const Duration(hours: 2)).millisecondsSinceEpoch ~/ 1000;
    expect(pillText(3, twoH, now: now), '3 new posts · newest 2h');
    expect(pillText(1, 0, now: now), '1 new post');
  });

  testWidgets('the bar drops down while its page loads, counts what came in, then hides', (t) async {
    LoadStatus.linger = const Duration(milliseconds: 60);
    LoadStatus.every = const Duration(milliseconds: 20);
    addTearDown(() {
      LoadStatus.linger = const Duration(seconds: 5);
      LoadStatus.every = const Duration(seconds: 2);
    });
    await t.runAsync(() => Db.savePosts(src, [post('a', 100)]));
    final st = LoadStatus(src);
    addTearDown(st.dispose);
    expect(st.extent, 0, reason: 'hidden until something loads');
    expect(const SourceAndFilterBar(sources: false).preferredSize.height, SourceAndFilterBar(sources: false, status: st).preferredSize.height);

    final done = Completer<void>();
    late Future<void> run;
    await t.runAsync(() async {
      run = PageLoad.run(() => done.future, source: src);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await Db.savePosts(src, [post('b', 200), post('c', 50)]); // one above the top, one below
      await Future<void>.delayed(const Duration(milliseconds: 100));
    });
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(milliseconds: 300));
    expect(st.extent, LoadStatus.height);
    expect(SourceAndFilterBar(sources: false, status: st).preferredSize.height,
        const SourceAndFilterBar(sources: false).preferredSize.height + LoadStatus.height,
        reason: 'the top bar grows by the bar, so nothing is covered');
    expect(st.text, 'Loading posts… · +1 newer · +1 older');

    await t.runAsync(() async {
      done.complete();
      await run;
      await Future<void>.delayed(const Duration(milliseconds: 30));
    });
    expect(st.text, startsWith('Done · +1 newer · +1 older'));
    expect(st.shown, isTrue);

    await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 150)));
    await t.pump(); // the slide-up starts on this frame
    await t.pump(const Duration(milliseconds: 300));
    expect(st.shown, isFalse);
    expect(st.extent, 0, reason: 'slides back up a moment after the load ends');
  });

  testWidgets('a bar that stays up keeps its time moving: "just now" becomes "9m ago"', (t) async {
    const fol = 'fol:77';
    final t0 = DateTime(2026, 12, 24, 12);
    var now = t0;
    LoadStatus.ageEvery = const Duration(milliseconds: 20);
    LoadStatus.clock = () => now;
    addTearDown(() {
      LoadStatus.ageEvery = const Duration(seconds: 30);
      LoadStatus.clock = DateTime.now;
      FollowingRefresher.active.value = null;
      followingStatus.value = null;
    });
    await t.runAsync(() => PageCheck.success(fol, now: t0));
    final st = LoadStatus(fol);
    addTearDown(st.dispose);
    await t.runAsync(() async {
      followingStatus.value = 'Arctic Shift is off (Settings) · checked your top 30 and 40 more through your Redlib';
      FollowingRefresher.active.value = fol;
      await Future<void>.delayed(const Duration(milliseconds: 100));
      FollowingRefresher.active.value = null;
      await Future<void>.delayed(const Duration(milliseconds: 100));
    });
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(milliseconds: 300)); // let the slide-down finish
    expect(st.shown, isTrue, reason: 'it stays up while the archive is off');
    expect(st.text, endsWith('last success just now'));

    var redraws = 0;
    st.addListener(() => redraws++);
    now = t0.add(const Duration(minutes: 9));
    await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
    expect(redraws, greaterThan(0), reason: 'nothing was checked, the bar redraws by itself');
    expect(st.text, endsWith('last success 9m ago'));
  });

  testWidgets('the bar sits between the title row and the search row', (t) async {
    LoadStatus.every = const Duration(milliseconds: 20);
    addTearDown(() => LoadStatus.every = const Duration(seconds: 2));
    final st = LoadStatus(src);
    addTearDown(st.dispose);
    await t.pumpWidget(MaterialApp(
        home: ListenableBuilder(
            listenable: st,
            builder: (_, _) => Scaffold(
                appBar: AppBar(title: const Text('Following'), bottom: SourceAndFilterBar(sources: false, status: st)),
                body: const SizedBox()))));
    final searchTop0 = t.getRect(find.byType(TextField)).top;
    final done = Completer<void>();
    late Future<void> run;
    await t.runAsync(() async {
      run = PageLoad.run(() => done.future, source: src);
      await Future<void>.delayed(const Duration(milliseconds: 100));
    });
    await t.pump();
    await t.pump(const Duration(milliseconds: 300));
    final line = t.getRect(find.byKey(const Key('load-status')));
    expect(line.top, greaterThanOrEqualTo(t.getRect(find.text('Following')).bottom), reason: 'under the title row');
    expect(line.bottom, lessThanOrEqualTo(t.getRect(find.byType(TextField)).top), reason: 'above the search row');
    expect(t.getRect(find.byType(TextField)).top, closeTo(searchTop0 + LoadStatus.height, 0.5), reason: 'the search row moves down');
    expect(t.takeException(), isNull);
    await t.runAsync(() async {
      done.complete();
      await run;
    });
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('a long line wraps and the bar grows, so the whole message shows', (t) async {
    t.view.physicalSize = const Size(800, 1200);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    const fol = 'fol:9';
    final st = LoadStatus(fol);
    addTearDown(st.dispose);
    followingStatus.value = 'Archive is behind · newest posts from a Redlib mirror: 2 of 30';
    addTearDown(() => followingStatus.value = null);
    await t.pumpWidget(MaterialApp(
        home: ListenableBuilder(
            listenable: st,
            builder: (context, _) {
              st.fit(context);
              return Scaffold(
                  appBar: AppBar(title: const Text('Following'), bottom: SourceAndFilterBar(sources: false, status: st)),
                  body: const SizedBox());
            })));
    final searchTop0 = t.getRect(find.byType(TextField)).top;
    addTearDown(() => FollowingRefresher.active.value = null);
    await t.runAsync(() async {
      FollowingRefresher.active.value = fol;
      await Future<void>.delayed(const Duration(milliseconds: 100));
    });
    await t.pump();
    await t.pump(const Duration(milliseconds: 300));
    expect(st.text, contains('2 of 30'));
    expect(st.full, greaterThan(LoadStatus.height), reason: 'two lines need a taller bar');
    expect(st.extent, st.full);
    final p = t.renderObject<RenderParagraph>(find.byKey(const Key('load-status')));
    expect(p.didExceedMaxLines, isFalse, reason: 'nothing cut off');
    expect(t.getRect(find.byKey(const Key('load-status'))).bottom, lessThanOrEqualTo(t.getRect(find.byType(TextField)).top));
    expect(t.getRect(find.byType(TextField)).top, closeTo(searchTop0 + st.full, 0.5));
    expect(t.takeException(), isNull);
    await t.runAsync(() async {
      FollowingRefresher.active.value = null;
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('off screen the bar stops counting posts', (t) async {
    const fol = 'fol:78';
    final every = LoadStatus.every;
    LoadStatus.every = const Duration(milliseconds: 20);
    addTearDown(() {
      LoadStatus.every = every;
      AppActive.set(true);
      FollowingRefresher.active.value = null;
      followingStatus.value = null;
    });
    final st = LoadStatus(fol);
    addTearDown(st.dispose);
    var redraws = 0;
    await t.runAsync(() async {
      FollowingRefresher.active.value = fol;
      await Future<void>.delayed(const Duration(milliseconds: 200));
      AppActive.set(false);
      await Future<void>.delayed(const Duration(milliseconds: 100)); // a count under way ends
      st.addListener(() => redraws++);
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(redraws, 0);
      AppActive.set(true);
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(redraws, greaterThan(0), reason: 'back on screen it goes on');
    });
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(milliseconds: 300)); // let the slide-down finish
  });
}
