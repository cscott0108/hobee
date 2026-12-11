import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hobee/archive.dart';
import 'package:hobee/filters.dart';
import 'package:hobee/nav.dart';
import 'package:hobee/search.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    deepSource.value = null;
    mainTab.value = 2;
    hideAdult.value = false;
  });
  tearDown(() {
    archiveUserSearch = Archive.searchUsers;
    archiveSubSearch = Archive.searchSubs;
    hideAdult.value = false;
  });

  Future<void> type(WidgetTester t, String s, {bool subs = false}) async {
    await t.pumpWidget(const MaterialApp(home: SearchScreen()));
    if (subs) await t.tap(find.text('Subreddits'));
    await t.enterText(find.byType(TextField), s);
    await t.pump(const Duration(milliseconds: 500));
    await t.pump();
  }

  test('user rows: exact match first, deleted dropped, stats kept', () {
    final rows = Archive.archiveUserRows([
      {'author': 'spez_fan', '_meta': {'num_posts': 12, 'last_post_at': 1700000000}},
      {'author': '[deleted]'},
      {'author': 'Spez', '_meta': {'num_posts': 549, 'last_post_at': 1752475161}},
      {'nope': 1},
    ], 'spez');
    expect(rows.map((r) => r['name']), ['Spez', 'spez_fan']);
    expect(archiveUserLine(rows.first), '549 posts · last post Jul 2025');
    expect(archiveUserLine({'name': 'x'}), 'From the archives');
  });

  test('a busy archive is asked once more before falling back to the exact name', () async {
    Archive.pacing = false;
    final asked = <String>[];
    Future<List<Map<String, dynamic>>> search(int busy) {
      asked.clear();
      return http.runWithClient(
          () => Archive.searchUsers('gallow'),
          () => MockClient((r) async {
                asked.add(r.url.queryParameters.containsKey('author_prefix') ? 'prefix' : 'exact');
                return asked.length <= busy
                    ? http.Response('{"data":null,"error":"Timeout. Maybe slow down a bit"}', 422)
                    : http.Response('{"data":[{"author":"GallowBoob"}]}', 200);
              }));
    }

    expect((await search(1)).single['name'], 'GallowBoob');
    expect(asked, ['prefix', 'prefix']);
    await search(2);
    expect(asked, ['prefix', 'prefix', 'exact']);
    expect((await search(2)).single[Archive.partialSuggestions], isTrue);
    expect((await search(1)).single[Archive.partialSuggestions], isNull);
    // Busy, and nobody has exactly that name: not "nothing starts with it".
    await expectLater(
        http.runWithClient(
            () => Archive.searchUsers('gallow'),
            () => MockClient((r) async => r.url.queryParameters.containsKey('author_prefix')
                ? http.Response('{"data":null,"error":"Timeout. Maybe slow down a bit"}', 422)
                : http.Response('{"data":[]}', 200))),
        throwsException);
  });

  testWidgets('logged out: user suggestions open Deep Search, below the search bar', (t) async {
    archiveUserSearch = (p) async => Archive.archiveUserRows([{'author': 'GallowBoob'}], p);
    await type(t, 'gallow');
    expect(t.getRect(find.byType(ListTile).first).top, greaterThanOrEqualTo(t.getRect(find.byType(AppBar)).bottom));
    await t.runAsync(() async {
      await t.tap(find.text('u/GallowBoob'));
      await Future<void>.delayed(const Duration(milliseconds: 300));
    });
    expect(mainTab.value, 1);
    expect(deepSource.value, 'deep:GallowBoob');
  });

  testWidgets('logged out: subreddits open subreddit search; adult ones stay hidden when Settings hides them', (t) async {
    archiveSubSearch = (p) async => [
          {'display_name': 'EarthPorn', 'subscribers': 5, 'public_description': 'Landscapes'},
          {'display_name': 'EarthAdult', 'subscribers': 5, 'over18': true},
        ];
    hideAdult.value = true;
    await type(t, 'earth', subs: true);
    expect(find.text('r/EarthAdult'), findsNothing);
    await t.runAsync(() async {
      await t.tap(find.text('r/EarthPorn'));
      await Future<void>.delayed(const Duration(milliseconds: 300));
    });
    expect(mainTab.value, 1);
    expect(deepSource.value, startsWith('sr:EarthPorn'));
  });

  testWidgets('logged out: a slow archive shows a hint, not an error', (t) async {
    archiveUserSearch = (p) async => throw Exception('timeout');
    await type(t, 'ab');
    expect(find.byKey(const Key('search-note')), findsOneWidget);
    expect(find.textContaining('open u/ab directly'), findsOneWidget);
  });
}
