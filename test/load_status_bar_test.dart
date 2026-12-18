import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hobee/app_active.dart';
import 'package:hobee/db.dart';
import 'package:hobee/gallery.dart';
import 'package:hobee/load_status_bar.dart';
import 'package:hobee/models.dart';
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
    LoadStatusBar.linger = const Duration(milliseconds: 60);
    LoadStatusBar.every = const Duration(milliseconds: 20);
    addTearDown(() {
      LoadStatusBar.linger = const Duration(seconds: 5);
      LoadStatusBar.every = const Duration(seconds: 2);
    });
    await t.runAsync(() => Db.savePosts(src, [post('a', 100)]));
    await t.pumpWidget(const MaterialApp(home: Scaffold(body: LoadStatusBar(src))));
    double opacity() => t.widget<AnimatedOpacity>(find.byType(AnimatedOpacity)).opacity;
    String text() => t.widget<Text>(find.byKey(const Key('load-status'))).data!;
    expect(opacity(), 0, reason: 'hidden until something loads');

    final done = Completer<void>();
    late Future<void> run;
    await t.runAsync(() async {
      run = PageLoad.run(() => done.future, source: src);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await Db.savePosts(src, [post('b', 200), post('c', 50)]); // one above the top, one below
      await Future<void>.delayed(const Duration(milliseconds: 100));
    });
    await t.pump();
    expect(opacity(), 1);
    expect(text(), 'Loading posts… · +1 newer · +1 older');

    await t.runAsync(() async {
      done.complete();
      await run;
      await Future<void>.delayed(const Duration(milliseconds: 30));
    });
    await t.pump();
    expect(text(), startsWith('Done · +1 newer · +1 older'));
    expect(opacity(), 1);

    await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 150)));
    await t.pumpAndSettle();
    expect(opacity(), 0, reason: 'hides a moment after the load ends');
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('in the top bar the line sits under the title and fits the bar', (t) async {
    LoadStatusBar.every = const Duration(milliseconds: 20);
    addTearDown(() => LoadStatusBar.every = const Duration(seconds: 2));
    await t.pumpWidget(MaterialApp(
        home: Scaffold(
            appBar: AppBar(
                title: const LoadStatusBar(src, title: Text('Following')),
                actions: [for (var i = 0; i < 4; i++) IconButton(onPressed: () {}, icon: const Icon(Icons.star))]))));
    final done = Completer<void>();
    late Future<void> run;
    await t.runAsync(() async {
      run = PageLoad.run(() => done.future, source: src);
      await Future<void>.delayed(const Duration(milliseconds: 100));
    });
    await t.pumpAndSettle();
    expect(find.text('Following'), findsOneWidget);
    final line = t.getRect(find.byKey(const Key('load-status')));
    expect(line.top, greaterThanOrEqualTo(t.getRect(find.text('Following')).bottom - 0.5), reason: 'under the title');
    expect(line.bottom, lessThanOrEqualTo(t.getRect(find.byType(AppBar)).bottom + 0.5), reason: 'inside the bar');
    expect(t.takeException(), isNull, reason: 'no overflow');
    await t.runAsync(() async {
      done.complete();
      await run;
    });
    await t.pumpWidget(const SizedBox());
  });
}
