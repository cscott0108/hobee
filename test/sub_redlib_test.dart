import 'package:flutter_test/flutter_test.dart';
import 'package:hobee/archive.dart';
import 'package:hobee/db.dart';
import 'package:hobee/public_sources.dart';
import 'package:hobee/sub_search.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

Map<String, dynamic> row(String id, int t, String sub, {bool pinned = false}) =>
    {'id': id, 'title': 't $id', 'subreddit': sub, 'author': 'a', 'permalink': '/r/$sub/comments/$id/', 'created_utc': t, if (pinned) 'stickied': true};

void main() {
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  late List<String?> asked; // the position of each listing request
  late Map<String?, PublicPage> pages;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    RedlibConfig.enabled.value = true;
    ArchiveConfig.enabled.value = {};
    SubSearch.redlibGap = Duration.zero;
    asked = [];
    Archive.subLivePage = (_, after) async {
      asked.add(after);
      return pages[after] ?? (throw PublicFail('timed out', ''));
    };
  });
  tearDown(() => ArchiveConfig.enabled.value = {ArchiveProvider.arcticShift});

  Future<Set<String>> saved(String src) async => {for (final p in await Db.load(src)) p.id};

  test('Arctic Shift off: a page and its older posts come through Redlib, to the end', () async {
    const s = 'sample_sub1', src = 'sr:$s';
    pages = {
      null: PublicPage([row('a1', 500, s), row('a2', 400, s)], 't3_a2', 'x'),
      't3_a2': PublicPage([row('a3', 300, s), row('zz', 290, 'other')], null, 'x'),
    };
    final hits = <Uri>[];
    await http.runWithClient(() async {
      expect(await SubSearch.fetchMore(src), 2);
      expect(await SubSearch.fetchMore(src), 1);
      expect(await SubSearch.fetchMore(src), -1);
    }, () => MockClient((r) async {
          hits.add(r.url);
          return http.Response('', 500);
        }));
    expect(await saved(src), {'a1', 'a2', 'a3'});
    expect(asked, [null, 't3_a2']);
    expect(hits, isEmpty, reason: 'the archive is never asked');
  });

  test('an answer with nothing new is a success, and paging skips pages already saved', () async {
    const s = 'sample_sub2', src = 'sr:$s';
    pages = {
      null: PublicPage([row('b1', 500, s)], 't3_b1', 'x'),
      't3_b1': PublicPage([row('b2', 400, s)], 't3_b2', 'x'),
      't3_b2': PublicPage([row('b3', 300, s)], 't3_b3', 'x'),
    };
    await SubSearch.fetchMore(src);
    await SubSearch.fetchMore(src);
    expect(await SubSearch.fetchMore(src, fromStart: true), 0);
    expect(await Db.cursor('rl|$src'), ('t3_b2', false), reason: 'a refresh keeps the older position');
    await Db.setCursor('rl|$src', 't3_b1');
    asked.clear();
    expect(await SubSearch.fetchMore(src), 1);
    expect(asked, ['t3_b1', 't3_b2']);
  });

  test('a refresh with only new posts goes back over the gap below them', () async {
    const s = 'sample_sub3', src = 'sr:$s';
    pages = {null: PublicPage([row('pin', 5, s, pinned: true), row('c1', 100, s)], 't3_c1', 'x')};
    await SubSearch.fetchMore(src);
    pages = {
      null: PublicPage([row('pin', 5, s, pinned: true), row('c9', 900, s)], 't3_c9', 'x'),
      't3_c9': PublicPage([row('c5', 500, s)], 't3_c5', 'x'),
    };
    expect(await SubSearch.fetchMore(src, fromStart: true), 1);
    expect(await SubSearch.fetchMore(src), 1);
    expect(await saved(src), {'pin', 'c1', 'c9', 'c5'});
  });

  test('a post saved without its video gets it when the listing has it; other saved posts stay as they are', () async {
    const s = 'sample_sub6', src = 'sr:$s';
    pages = {null: PublicPage([row('e1', 500, s), row('e2', 400, s)], 't3_e2', 'x')};
    await SubSearch.fetchMore(src);
    pages = {
      null: PublicPage([
        {...row('e1', 500, s), 'url': 'https://v.redd.it/abc123'},
        {...row('e2', 400, s), 'title': 'changed'},
      ], 't3_e2', 'x'),
    };
    await SubSearch.fetchMore(src, fromStart: true);
    final by = {for (final p in await Db.load(src)) p.id: p};
    expect(by['e1']!.media, hasLength(1));
    expect(by['e2']!.title, 't e2');
    expect(await Db.cursor('rl|$src'), ('t3_e2', false));
  });

  test('after the update, subreddit pages read their older posts again; other positions stay', () async {
    await Db.setCursor('rl|sr:sample_sub7', 't3_x');
    await Db.setCursor('sr:sample_sub7', '123');
    await Db.v15(await Db.db);
    expect(await Db.cursor('rl|sr:sample_sub7'), (null, false));
    expect(await Db.cursor('sr:sample_sub7'), ('123', false));
  });

  test('Arctic Shift on but down: Redlib carries the page; both down shows an error', () async {
    ArchiveConfig.enabled.value = {ArchiveProvider.arcticShift};
    const s = 'sample_sub4', src = 'sr:$s';
    pages = {null: PublicPage([row('d1', 500, s)], 't3_d1', 'x')};
    await http.runWithClient(() async {
      expect(await SubSearch.fetchMore(src), 1);
      expect(await SubSearch.fetchMore(src, fromStart: true), 0, reason: 'Redlib answered: not a failure');
      await expectLater(SubSearch.fetchMore(src), throwsA(predicate((e) => '$e'.contains('server error'))));
    }, () => MockClient((_) async => http.Response('{"error":"Technical difficulties"}', 500)));
  });

  test('Arctic Shift off and Redlib failing says so', () async {
    pages = {};
    await expectLater(SubSearch.fetchMore('sr:sample_sub5'), throwsA(predicate((e) => '$e' == 'Redlib: timed out')));
  });

  test('Arctic Shift off: profile stats are not looked up', () async {
    var hits = 0;
    await http.runWithClient(() async {
      expect(await Archive.userStats('sample_user1'), isNull);
      expect(await Archive.karma('sample_user1'), isNull);
    }, () => MockClient((_) async {
          hits++;
          return http.Response('', 500);
        }));
    expect(hits, 0);
  });
}
