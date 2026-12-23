import 'app_active.dart' show PageLoad;
import 'following.dart';
import 'page_check.dart';
import 'net_guard.dart';
import 'reddit_session.dart';
import 'dart:convert';
import 'package:http/http.dart' as http;
import 'archive.dart';
import 'auth.dart';
import 'db.dart';
import 'models.dart';
import 'sub_search.dart';

class Api {
  static Future<Map<String, dynamic>> get(String path, [Map<String, String>? q]) async {
    final a = Auth.i;
    // No client-ID login but your own Reddit session (Phase 7): the same pages from www.reddit.com.
    if (!a.loggedIn && RedditSession.cookie.value != null) return RedditSession.getJson(path, q);
    for (var attempt = 0; attempt < 2; attempt++) {
      final t = await a.token(force: attempt == 1);
      final r = await http.get(Uri.https('oauth.reddit.com', path, {'raw_json': '1', ...?q}),
          headers: {'Authorization': 'bearer $t', 'User-Agent': a.userAgent}).timeout(const Duration(seconds: 25));
      if (r.statusCode == 401 && attempt == 0) continue;
      if (r.statusCode != 200) throw Exception('HTTP ${r.statusCode} for $path');
      final j = jsonDecode(r.body);
      if (j is! Map<String, dynamic>) throw Exception('Unexpected response for $path');
      return j;
    }
    throw Exception('Unauthorized');
  }

  /// source examples: "submitted", "saved", "upvoted", "r/pics"
  static String pathFor(String source) {
    final parts = source.split('|');
    final sort = (parts.length > 1 ? parts[1] : 'new').split(':')[0];
    if (source.startsWith('home')) return '/$sort';
    if (source.startsWith('r/')) return '/${parts[0]}/${sort == 'best' ? 'hot' : sort}';
    if (source.startsWith('u/')) return '/user/${parts[0].substring(2)}/submitted';
    return '/user/${Auth.i.username ?? RedditSession.username.value}/$source';
  }

  static String? _timeFor(String source) {
    final parts = source.split('|');
    if (parts.length < 2) return null;
    final st = parts[1].split(':');
    return st.length > 1 ? st[1] : null;
  }

  /// Fetch next page for source, cache it, return number of new posts. Returns -1 if done.
  static Future<int> fetchMore(String source, {bool fromStart = false}) async {
    if (NetGuard.paused) throw const NetPausedException();
    // A user or subreddit page you opened goes first: the Following round waits while it loads.
    if (isSubSearch(source) || isDeep(source)) {
      // The newest posts are read on a refresh or the first page: that counts as the channel's Following check.
      final newest = fromStart || await Db.count(source) == 0;
      final int n;
      try {
        n = await PageLoad.run(() => isDeep(source)
            ? Archive.fetchMore(source, fromStart: fromStart)
            : SubSearch.fetchMore(source, fromStart: fromStart), source: source);
      } catch (e) {
        if (newest) await PageCheck.failure(source, e).catchError((_) {});
        rethrow;
      }
      if (newest) await PageCheck.success(source).catchError((_) {});
      if (newest && n >= 0) {
        try {
          await Following.pageChecked(source);
        } catch (_) {}
      }
      return n;
    }
    if (isFollowing(source)) {
      // Refresh rounds run in FollowingRefresher (not tied to the grid's timeout); the grid reloads on
      // Following.version. Scrolling pages back only while no round is running.
      if (fromStart || !Following.started(source) || Following.refreshing(source)) {
        FollowingRefresher.start(source, fromStart: fromStart);
        return 0;
      }
      if (FollowingRefresher.running(source)) return 0;
      return Following.fetchMore(source);
    }
    final (after, done) = await Db.cursor(source);
    if (done && !fromStart) return -1;
    final j = await get(pathFor(source), {
      'limit': '100',
      if (!fromStart && after != null) 'after': after,
      if (source == 'saved') 'type': 'links',
      if (source.startsWith('u/') && source.contains('|')) 'sort': source.split('|')[1].split(':')[0],
      if (_timeFor(source) != null) 't': _timeFor(source)!,
    });
    final children = (j['data']['children'] as List);
    final posts = children
        .where((c) => c['kind'] == 't3')
        .map((c) => Post.fromJson(Map<String, dynamic>.from(c['data'])))
        .whereType<Post>()
        .toList();
    await Db.savePosts(source, posts);
    if (!fromStart) await Db.setCursor(source, j['data']['after']);
    if (fromStart && after == null && !done) await Db.setCursor(source, j['data']['after']);
    return posts.length;
  }
}
