import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hobee/archive.dart';
import 'package:hobee/db.dart';
import 'package:hobee/find_ui.dart';
import 'package:hobee/models.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

// "Search everything saved": reads the posts in steps, not all of them at once, and still finds old ones.
Post post(int i) => Post.fromJson({
      'id': 'p$i', 'title': i == 1190 ? 'a zebra crossing' : 'post number$i', 'subreddit': 'sample_sub', 'author': 'sample_user',
      'created_utc': 1700000000 - i, 'is_self': true, 'selftext': 'body', 'permalink': '/p$i',
    })!;

void main() {
  Archive.pacing = false;
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  testWidgets('saved posts are read in steps; a search finds old posts, also one letter off', (t) async {
    SharedPreferences.setMockInitialValues({});
    await t.runAsync(() async {
      await (await Db.db).delete('posts');
      await Db.savePosts('fol:1', [for (var i = 0; i < 1200; i++) post(i)]);
    });

    Future<void> settle() async {
      for (var i = 0; i < 12; i++) {
        await t.runAsync(() => Future.delayed(const Duration(milliseconds: 100)));
        await t.pump(const Duration(milliseconds: 200));
      }
    }

    await t.pumpWidget(const MaterialApp(home: CacheSearchScreen()));
    await settle();
    expect(find.text('Everything 500+'), findsOneWidget);

    await t.enterText(find.byType(TextField), 'zebra');
    await settle();
    expect(find.text('Everything 1'), findsOneWidget);

    await t.enterText(find.byType(TextField), 'zebre');
    await settle();
    expect(find.text('Everything 1'), findsOneWidget, reason: 'no exact match: close spellings');

    await t.enterText(find.byType(TextField), 'u/sample_user zebra');
    await settle();
    expect(find.text('Everything 1'), findsOneWidget);

    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(minutes: 3));
    expect(t.takeException(), isNull);
  });
}
