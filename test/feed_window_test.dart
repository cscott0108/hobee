import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hobee/archive.dart';
import 'package:hobee/db.dart';
import 'package:hobee/feed.dart';
import 'package:hobee/filters.dart';
import 'package:hobee/models.dart';
import 'package:hobee/source_bar.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

// Card, Slides and Compact on a big list: read in steps like the grid, not all saved posts at once.
Post post(int i) => Post.fromJson({
      'id': 'p$i', 'title': i == 187 ? 'zebra' : 'post number$i', 'subreddit': 'sample_sub', 'author': 'sample_user', 'created_utc': 1700000000 - i,
      'is_self': true, 'selftext': 'body', 'permalink': '/p$i',
    })!;

void main() {
  Archive.pacing = false;
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  testWidgets('a big list is read in steps, shows that it is loading, and a search still finds older posts', (t) async {
    SharedPreferences.setMockInitialValues({});
    final min0 = Db.windowMin, step0 = Db.windowStep, src0 = currentSource.value;
    Db.windowMin = 20;
    Db.windowStep = 10;
    addTearDown(() {
      Db.windowMin = min0;
      Db.windowStep = step0;
      currentSource.value = src0;
      searchQuery.value = '';
      postLayout.value = PostLayout.gallery;
      mediaFilter.value = const TypeFilter();
    });
    await t.runAsync(() async {
      await (await Db.db).delete('posts');
      await Db.savePosts('fol:1', [for (var i = 0; i < 200; i++) post(i)]);
    });
    currentSource.value = 'fol:1';
    postLayout.value = PostLayout.compact;
    mediaFilter.value = TypeFilter.just(MediaFilter.text);

    Future<void> settle() async {
      for (var i = 0; i < 10; i++) {
        await t.runAsync(() => Future.delayed(const Duration(milliseconds: 60)));
        await t.pump(const Duration(milliseconds: 200));
      }
    }

    final list = find.descendant(of: find.byType(RefreshIndicator), matching: find.byType(ListView));
    int shown() => t.widget<ListView>(list).childrenDelegate.estimatedChildCount! - 1; // the last one is the footer

    await t.pumpWidget(const MaterialApp(home: FeedScreen(sources: false)));
    expect(find.byKey(const Key('footer-loading')), findsOneWidget);
    expect(find.text('Nothing to show yet.'), findsNothing);

    await settle();
    expect(shown(), 30, reason: 'enough to scroll, not all 200');
    expect(t.getTopLeft(find.byType(ListTile).first).dy, greaterThanOrEqualTo(t.getBottomLeft(find.byType(AppBar)).dy),
        reason: 'the first post sat behind the search and filter rows');

    await t.drag(list, const Offset(0, -4000));
    await settle();
    expect(shown(), greaterThan(30));
    expect(shown(), lessThan(200));

    searchQuery.value = 'zebra';
    await settle();
    expect(shown(), 1, reason: 'the search looks through all saved posts');

    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(minutes: 3));
    expect(t.takeException(), isNull);
  });
}
