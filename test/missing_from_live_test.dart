import 'package:flutter_test/flutter_test.dart';
import 'package:hobee/archive.dart';
import 'package:hobee/db.dart';
import 'package:hobee/filters.dart';
import 'package:hobee/find.dart';
import 'package:hobee/models.dart';
import 'package:hobee/public_sources.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

Map<String, dynamic> row(String id, int t, {bool pinned = false}) =>
    {'id': id, 'title': 't $id', 'subreddit': 's', 'author': 'a', 'permalink': '/r/s/comments/$id/', 'created_utc': t, if (pinned) 'stickied': true};

void main() {
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  test('archive posts inside the live stretch but not listed are missing', () {
    final live = [row('a', 500, pinned: true), row('b', 400), row('d', 200)];
    final archive = [row('new', 450), row('b', 400), row('c', 300), row('d', 200), row('old', 100)];
    // 'new' is newer than the listing and 'old' older: unknown. The old pinned post doesn't stretch the window.
    expect(missingFromLive(archive, live), {'c'});
    expect(missingFromLive(archive, [row('b', 400)]), isEmpty, reason: 'one post says nothing about a stretch');
    expect(missingFromLive(archive, [row('p', 50, pinned: true), row('b', 400), row('d', 200)]), {'c'});
  });

  test('a missing post counts as removed', () {
    final p = Post.fromJson(row('c', 300)..['_hobee_missing'] = true)!;
    expect(isRemoved(p), isTrue);
    expect(statusOf(p), PostStatus.removed);
  });

  test('Redlib marks pinned posts', () {
    String post(String id, String cls) => '<div class="post$cls" id="$id"><h2 class="post_title"><a href="/r/s/comments/$id/x/">T</a></h2>'
        '<span class="created" title="Oct 09 2026, 16:14:29 UTC"></span></div>';
    final p = Redlib.parse('https://r.example', '<div id="posts">${post('aa', ' stickied')}${post('bb', '')}</div>', '');
    expect([for (final r in p.rows) r['id']], ['aa', 'bb']);
    expect(p.rows[0]['stickied'], isTrue);
    expect(p.rows[1].containsKey('stickied'), isFalse);
  });

  test('subreddit page marks posts Live or Removed from the newest listing', () async {
    SharedPreferences.setMockInitialValues({});
    RedlibConfig.enabled.value = true;
    Archive.subLive = (_) async => [row('b', 400), row('d', 200)];
    const src = 'sr:missingtest';
    final posts = [for (final (id, t) in [('b', 400), ('c', 300), ('d', 200), ('old', 100)]) Post.fromJson(row(id, t))!];
    await Db.savePosts(src, posts);
    await Archive.markSubLive(src, 'missingtest', posts);
    final got = {for (final p in await Db.load(src)) p.id: statusOf(p)};
    expect(got, {'b': PostStatus.live, 'c': PostStatus.removed, 'd': PostStatus.live, 'old': PostStatus.archive});
    expect(pageSaved.value?.source, src);
  });

  test('subreddit page adds posts the archive does not have yet', () async {
    SharedPreferences.setMockInitialValues({});
    RedlibConfig.enabled.value = true;
    Archive.subLive = (_) async => [row('n2', 700), row('n1', 600), row('b', 400)];
    const src = 'sr:s';
    final posts = [for (final (id, t) in [('b', 400), ('c', 300)]) Post.fromJson(row(id, t))!];
    await Db.savePosts(src, posts);
    expect(await Archive.markSubLive(src, 's', posts), 2, reason: 'counted, for "+N newer"');
    // The archive failed (nothing from it): every listed post is new.
    expect(await Archive.markSubLive('sr:s2', 's', const []), 3);
    final got = {for (final p in await Db.load(src)) p.id: statusOf(p)};
    expect(got['n1'], PostStatus.live);
    expect(got['n2'], PostStatus.live);
    expect(got.length, 4);
  });

  test('Hide removed posts hides them unless the Removed chip is chosen', () {
    final gone = Post.fromJson(row('c', 300)..['_hobee_missing'] = true)!;
    final flagged = Post.fromJson(row('e', 300)..['removed_by_category'] = 'moderator')!;
    final up = Post.fromJson(row('b', 400))!;
    expect(hideRemoved.value, isTrue, reason: 'on by default');
    expect([gone, flagged, up].where(removedHidden).map((p) => p.id), ['c', 'e']);
    statusFilter.value = {PostStatus.removed};
    expect(removedHidden(gone), isFalse);
    statusFilter.value = {};
    hideRemoved.value = false;
    expect(removedHidden(gone), isFalse);
    hideRemoved.value = true;
  });
}
