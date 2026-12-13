import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hobee/app_active.dart';
import 'package:hobee/archive.dart';
import 'package:hobee/db.dart';
import 'package:hobee/filters.dart';
import 'package:hobee/source_bar.dart' show currentSource;
import 'package:hobee/public_sources.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  test('a date filter stays with its page and is not carried to the next one', () async {
    // A date left in the saved Deep Search filters (what made the slow page) is not put on pages any more.
    SharedPreferences.setMockInitialValues({'filters.deep': '{"m":0,"q":"","st":[],"d":[1775001600000,1780185600000]}'});
    await loadFilterPrefs();
    currentSource.value = 'deep:first_user';
    expect(dateRange.value, isNull);
    final r = DateTimeRange(start: DateTime(2026, 4, 1), end: DateTime(2026, 5, 31));
    dateRange.value = r;
    currentSource.value = 'deep:second_user';
    expect(dateRange.value, isNull, reason: 'another page opens without the first page\'s dates');
    currentSource.value = 'deep:first_user';
    expect(dateRange.value, r, reason: 'back on the first page, its dates come back');
    dateRange.value = null;
    currentSource.value = 'deep:second_user';
    currentSource.value = 'deep:first_user';
    expect(dateRange.value, isNull, reason: 'cleared stays cleared');
  });

  test('with a date filter the archive is asked straight for those dates, keeping the full history\'s place', () async {
    SharedPreferences.setMockInitialValues({});
    Archive.pacing = false;
    RedlibConfig.enabled.value = false;
    RedlibConfig.rssEnabled.value = false;
    const start = 1775001600, end = 1780272000;
    Archive.window = () => (start: start, end: end);
    final asked = <Uri>[];
    var reddit = 0;
    Future<int> load() => http.runWithClient(() => Archive.fetchMore('deep:window_user'), () => MockClient((q) async {
          if (q.url.host.endsWith('reddit.com') && !q.url.host.contains('arctic')) {
            reddit++;
            return http.Response('no', 403);
          }
          asked.add(q.url);
          return http.Response('{"data":[]}', 200);
        }));
    await load();
    expect(asked, isNotEmpty);
    expect(asked.every((u) => u.queryParameters['before'] == '$end'), isTrue, reason: 'starts at the end of the dates, not the newest');
    expect(reddit, 0, reason: 'the live listing only has the newest posts');
    expect(await Db.cursor('arch|deep:window_user'), (null, false), reason: 'the full history\'s place is untouched');
    expect(await load(), -1, reason: 'the dates are all loaded');
    Archive.window = () => null;
  });

  test('the Following round waits while a page loads, and a few seconds more', () async {
    PageLoad.reset();
    PageLoad.poll = const Duration(milliseconds: 5);
    var released = false;
    final loading = PageLoad.run(() => Future<void>.delayed(const Duration(milliseconds: 40)));
    expect(PageLoad.busy, isTrue);
    final waiter = PageLoad.wait().then((_) => released = true);
    await loading;
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(released, isFalse, reason: 'a page often asks for its next batch right away');
    PageLoad.reset();
    await waiter;
    expect(released, isTrue);
  });
}
