import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hobee/archive.dart';
import 'package:hobee/archive_ui.dart';
import 'package:hobee/db.dart';
import 'package:hobee/public_sources.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    Archive.pacing = false;
    RedlibConfig.enabled.value = false;
    RedlibConfig.rssEnabled.value = false;
  });
  tearDown(() {
    LiveGate.now = DateTime.now;
    LiveGate.reset();
    RedlibConfig.enabled.value = true;
    RedlibConfig.rssEnabled.value = true;
    archiveStatus.value = [];
  });

  /// Loads a page of [name]; returns how often reddit.com was asked. The archive has no posts.
  Future<int> load(String name, int redditCode) async {
    var asked = 0;
    await http.runWithClient(
        () => Archive.fetchMore('deep:$name'),
        () => MockClient((r) async {
              if (r.url.host == 'www.reddit.com') {
                asked++;
                return http.Response('no', redditCode);
              }
              return http.Response('{"data":[]}', 200);
            }));
    return asked;
  }

  test('after Reddit refuses once, other profiles skip it until the pause is over', () async {
    var t = DateTime(2026, 12, 10, 18);
    LiveGate.now = () => t;
    expect(await load('gate_a', 403), 1);
    expect(archiveStatus.value.where(isLiveBlocked), hasLength(1));
    expect(await load('gate_b', 403), 0);
    expect(archiveStatus.value.where(isLiveBlocked), hasLength(1));
    t = t.add(LiveGate.pause + const Duration(seconds: 1));
    expect(await load('gate_c', 403), 1);
  });

  test('a profile still finishes while live Reddit is paused, so Load all ends', () async {
    LiveGate.block();
    await load('gate_done', 403);
    expect(await http.runWithClient(() => Archive.fetchMore('deep:gate_done'), () => MockClient((_) async => http.Response('{"data":[]}', 200))), -1);
  });

  test('one deleted user (404) does not pause live Reddit for everyone', () async {
    await load('gate_deleted', 404);
    expect(LiveGate.skip, isFalse);
  });

  test('only a refusal counts, not a flaky connection', () {
    expect(LiveGate.isRefusal('timed out'), isFalse);
    expect(LiveGate.isRefusal('network error'), isFalse);
    expect(LiveGate.isRefusal('unavailable (HTTP 404)'), isFalse);
    expect(LiveGate.isRefusal('unavailable (HTTP 403)'), isTrue);
    expect(LiveGate.isRefusal('unavailable (HTML page)'), isTrue);
  });

  testWidgets('one calm note with Try live again', (t) async {
    LiveGate.block();
    archiveStatus.value = const [
      ProviderStatus(ArchiveProvider.arcticShift, count: 40),
      ProviderStatus(null, name: liveLabel, error: liveBlocked),
    ];
    var retries = 0;
    await t.pumpWidget(MaterialApp(home: Scaffold(body: SingleChildScrollView(child: DeepStatusPanel(
        all: const [], bulk: false, done: false, bulkPages: 0, oldest: '', onRetry: () => retries++,
        onFetchAll: () {}, onCancel: () {}, onShowText: () {})))));
    expect(find.byKey(const Key('live-blocked-note')), findsOneWidget);
    await t.tap(find.byKey(const Key('live-try-again')));
    expect(retries, 1);
    expect(LiveGate.skip, isFalse);
  });

  test('the archive's posts are saved before live Reddit answers, so the page fills at once', () async {
    final reddit = Completer<void>();
    final row = '{"data":[{"id":"early1","title":"t","subreddit":"s","author":"early_user","permalink":"/p",'
        '"created_utc":1765000000,"url":"https://i.redd.it/early1.jpg","post_hint":"image"}]}';
    ({String source, int at})? seen;
    var savedBeforeLive = 0;
    void listen() => seen = pageSaved.value;
    pageSaved.addListener(listen);
    addTearDown(() => pageSaved.removeListener(listen));
    final load = http.runWithClient(
        () => Archive.fetchMore('deep:early_user'),
        () => MockClient((r) async {
              if (r.url.host == 'www.reddit.com') {
                await reddit.future; // live Reddit is slow
                return http.Response('no', 403);
              }
              return http.Response(r.url.queryParameters['author'] == 'early_user' ? row : '{"data":[]}', 200);
            }));
    for (var i = 0; i < 100 && seen == null; i++) {
      await Future.delayed(const Duration(milliseconds: 10));
    }
    expect(seen?.source, 'deep:early_user', reason: 'saved while live Reddit is still being asked');
    savedBeforeLive = await Db.count('deep:early_user');
    reddit.complete();
    await load;
    expect(savedBeforeLive, 1);
    expect(await Db.count('deep:early_user'), 1);
  });
}
