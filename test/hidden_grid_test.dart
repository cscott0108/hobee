import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hobee/archive.dart';
import 'package:hobee/db.dart';
import 'package:hobee/filters.dart';
import 'package:hobee/gallery.dart';
import 'package:hobee/models.dart';
import 'package:hobee/pace_log.dart';
import 'package:hobee/source_bar.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

// Text posts: the grid shows none of them, so on screen it keeps looking further down the saved ones.
Post post(int i) => Post.fromJson({
      'id': 'p$i', 'title': 'post $i', 'subreddit': 'sample_sub', 'author': 'sample_user', 'created_utc': 1700000000 - i,
      'is_self': true, 'selftext': 'body', 'permalink': '/p$i',
    })!;

void main() {
  Archive.pacing = false;
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  testWidgets('a grid under another page loads nothing more until it is back on screen', (t) async {
    SharedPreferences.setMockInitialValues({});
    final min0 = Db.windowMin, step0 = Db.windowStep, src0 = currentSource.value;
    Db.windowMin = 20;
    Db.windowStep = 10;
    addTearDown(() {
      Db.windowMin = min0;
      Db.windowStep = step0;
      currentSource.value = src0;
    });
    await t.runAsync(() async {
      await (await Db.db).delete('posts');
      await PaceLog.clear();
      await Db.savePosts('fol:1', [for (var i = 0; i < 200; i++) post(i)]);
    });
    currentSource.value = 'fol:1';

    Future<void> show(bool onScreen) async {
      await t.pumpWidget(MaterialApp(home: TickerMode(enabled: onScreen, child: const GalleryScreen(sources: false))));
      for (var i = 0; i < 8; i++) {
        await t.runAsync(() => Future.delayed(const Duration(milliseconds: 60)));
        await t.pump(const Duration(milliseconds: 200));
      }
    }

    Future<int> grown() async =>
        (await t.runAsync(() async => (await PaceLog.all()).where((e) => e.kind == 'grid_grow_db').length))!;

    // Covered while it was still reading its posts.
    await show(false);
    expect(await grown(), 0, reason: 'it went on to 3000 posts, out of sight');

    await show(true);
    expect(await grown(), greaterThan(0), reason: 'back on screen it goes on');

    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(minutes: 3));
    expect(t.takeException(), isNull);

    // The Text filter: the grid offers the layout that shows them, instead of an empty page that keeps loading.
    mediaFilter.value = TypeFilter.just(MediaFilter.text);
    addTearDown(() => mediaFilter.value = const TypeFilter());
    await t.runAsync(PaceLog.clear);
    await show(true);
    expect(find.byKey(const Key('text-layout')), findsOneWidget);
    expect(await grown(), 0);
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(minutes: 3));
    expect(t.takeException(), isNull);
  });
}
