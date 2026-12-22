import 'error_text.dart';
import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart' show NetworkImageLoadException;
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'api.dart';
import 'auth.dart';
import 'db.dart';
import 'pace_log.dart';
import 'find.dart';
import 'models.dart';
import 'public_sources.dart';

const appVersion = '1.7.0';
const _ua = 'android:io.github.cscott0108.hobees:v$appVersion (gallery app)';

/// The User-Agent every request sends: says plainly it's Hobees.
const hobeesUserAgent = _ua;

/// Archive providers. Order + enabled state are user-configurable in Settings.
enum ArchiveProvider { pullpush, arcticShift }

const archiveLabels = {ArchiveProvider.pullpush: 'PullPush', ArchiveProvider.arcticShift: 'Arctic Shift'};

class ArchiveConfig {
  static final order = ValueNotifier<List<ArchiveProvider>>([ArchiveProvider.pullpush, ArchiveProvider.arcticShift]);
  // PullPush now 429s all free API traffic, so it is off by default (still toggleable).
  static final enabled = ValueNotifier<Set<ArchiveProvider>>({ArchiveProvider.arcticShift});
  /// Optional paid PullPush key; sent as a header only when set.
  static final pullpushKey = ValueNotifier<String>('');

  static Future<void> load() async {
    final sp = await SharedPreferences.getInstance();
    final o = sp.getStringList('archOrder');
    if (o != null) {
      final l = o.map((n) => ArchiveProvider.values.where((p) => p.name == n)).expand((x) => x).toList();
      for (final p in ArchiveProvider.values) {
        if (!l.contains(p)) l.add(p);
      }
      order.value = l;
    }
    final e = sp.getStringList('archEnabled');
    if (e != null) enabled.value = ArchiveProvider.values.where((p) => e.contains(p.name)).toSet();
    // One-time migration (1.3.2): switch PullPush off for existing installs.
    if (sp.getBool('ppOff132') != true) {
      enabled.value = {...enabled.value}..remove(ArchiveProvider.pullpush);
      if (enabled.value.isEmpty) enabled.value = {ArchiveProvider.arcticShift};
      await sp.setBool('ppOff132', true);
      await sp.setStringList('archEnabled', enabled.value.map((p) => p.name).toList());
    }
    pullpushKey.value = sp.getString('pullpushKey') ?? '';
  }

  static Future<void> setPullpushKey(String k) async {
    pullpushKey.value = k.trim();
    final sp = await SharedPreferences.getInstance();
    await sp.setString('pullpushKey', pullpushKey.value);
  }

  static Future<void> save() async {
    final sp = await SharedPreferences.getInstance();
    await sp.setStringList('archOrder', order.value.map((p) => p.name).toList());
    await sp.setStringList('archEnabled', enabled.value.map((p) => p.name).toList());
  }
}

/// Short user-visible note, e.g. 'PullPush unavailable, using Arctic Shift'.
final archiveNote = ValueNotifier<String?>(null);

/// Per-provider result of the last archive page, for precise status text.
class ProviderStatus {
  final ArchiveProvider? provider; // null = Reddit public listing
  final int? count; // posts returned (null on error)
  final String? error; // short reason, e.g. 'blocked (rate-limited)'
  final String? detail; // raw error for the expandable detail
  final String? name; // label override for no-login sources (RSS, Redlib)
  const ProviderStatus(this.provider, {this.count, this.error, this.detail, this.name});
  bool get ok => error == null;
  String get label => name ?? (provider == null ? 'Reddit public' : archiveLabels[provider]!);
}

final archiveStatus = ValueNotifier<List<ProviderStatus>>([]);

/// A user or subreddit page saved archive posts before its page load finished (live Reddit was still being
/// asked), so the grid can show them at once.
final pageSaved = ValueNotifier<({String source, int at})?>(null);

/// The one status row shown for live Reddit (JSON, RSS, Redlib) while it refuses Hobees (see [LiveGate]).
const liveLabel = 'Live Reddit', liveBlocked = 'blocked by Reddit';
bool isLiveBlocked(ProviderStatus s) => s.provider == null && s.error == liveBlocked;

class ArchiveError implements Exception {
  final String message;
  ArchiveError(this.message);
  @override
  String toString() => message;
}

class _Unavailable implements Exception {
  final String why, detail;
  _Unavailable(this.why, [String? detail]) : detail = detail ?? why;
  @override
  String toString() => why;
}

String _bodySnippet(String b) => bodySnippet(b);

/// Source key: "deep:NAME" or "deep:NAME@SUB".
bool isDeep(String source) => source.startsWith('deep:');
(String, String?) deepParts(String source) {
  final s = source.substring(5);
  final i = s.indexOf('@');
  return i < 0 ? (s, null) : (s.substring(0, i), s.substring(i + 1));
}

/// True when an image load failed because the file was deleted (HTTP 404 / 410), not for being offline or rate limited.
bool isGoneError(Object err) => err is NetworkImageLoadException && (err.statusCode == 404 || err.statusCode == 410);

/// True when an image load failed with refused or deleted (401 / 403 / 404 / 410). Only proof of deletion for
/// posts Reddit already marks removed.
bool isRefusedError(Object err) => err is NetworkImageLoadException && const {401, 403, 404, 410}.contains(err.statusCode);

bool isLive(Post p) => p.raw['_hobee_live'] == true;
bool isRemoved(Post p) {
  final r = p.raw;
  return r['removed_by_category'] != null || r['author'] == '[deleted]' || r['selftext'] == '[removed]' || r['selftext'] == '[deleted]' ||
      r['_hobee_missing'] == true;
}

/// Ids of [archive] posts that Reddit no longer lists. The archives save posts within minutes, before most
/// removals, so they rarely know. A newest-first [live] listing shows everything still up between its newest and
/// its oldest post; an archive post from that stretch that isn't in it was removed or deleted. Pinned posts
/// sit out of date order and don't count; posts outside the stretch stay unknown.
Set<String> missingFromLive(Iterable<Map> archive, List<Map> live) {
  final ts = [
    for (final d in live)
      if (d['stickied'] != true && d['pinned'] != true) Archive._ts(d)
  ].where((t) => t > 0).toList();
  if (ts.length < 2) return {};
  final lo = ts.reduce((a, b) => a < b ? a : b), hi = ts.reduce((a, b) => a > b ? a : b);
  final ids = {for (final d in live) '${d['id']}'};
  return {
    for (final r in archive)
      if (!ids.contains('${r['id']}') && Archive._ts(r) >= lo && Archive._ts(r) <= hi) '${r['id']}'
  };
}

class Archive {
  static final Map<String, DateTime> _last = {};

  static final Map<String, Future<void>> _gate = {};

  /// ~1 request/second per host. Calls are queued, so parallel callers (archive page, profile query, user stats,
  /// karma) no longer read the same timestamp and fire together. Arctic Shift answers such bursts with
  /// HTTP 422 'Timeout. Maybe slow down a bit', which left the profile with no posts and no stats.
  /// Tests turn this off: widget tests run on a fake clock, so real-time pacing would leave timers pending.
  @visibleForTesting
  static bool pacing = true;

  static const _bgKey = #hobeeBackgroundRequest;
  static final Map<String, int> _fgWaiting = {};
  static final Map<String, DateTime> _fgLast = {};

  /// After a request for the page you're looking at, background requests to that host wait this long, so a
  /// page's next request doesn't queue behind them.
  static Duration giveWay = const Duration(seconds: 2);

  /// Who made a request, for the pace log.
  static String _caller() => Zone.current[_bgKey] == true ? (PaceLog.inBackgroundTask ? 'background' : 'refresher') : 'page';

  /// Runs [f] as background work (the Following refresher): its requests give way to the open page's.
  static Future<T> background<T>(Future<T> Function() f) => runZoned(f, zoneValues: {_bgKey: true});

  @visibleForTesting
  static Future<void> paceForTest(String host) => _pace(host);

  static Future<void> _pace(String host) async {
    if (!pacing) return;
    final bg = Zone.current[_bgKey] == true;
    if (bg) {
      bool busy() => (_fgWaiting[host] ?? 0) > 0 || (_fgLast[host] != null && DateTime.now().difference(_fgLast[host]!) < giveWay);
      while (busy()) {
        await Future<void>.delayed(const Duration(milliseconds: 250));
      }
    } else {
      _fgWaiting[host] = (_fgWaiting[host] ?? 0) + 1;
    }
    try {
      await _paceInOrder(host);
    } finally {
      if (!bg) {
        _fgWaiting[host] = (_fgWaiting[host] ?? 1) - 1;
        _fgLast[host] = DateTime.now();
      }
    }
  }

  /// After a 429 every request to that host waits until the reset time the server gave.
  static final Map<String, DateTime> _holdUntil = {};

  /// The reset time from a 429's headers: `x-ratelimit-reset-at` (ms since epoch) or `x-ratelimit-reset`
  /// (seconds from now), capped at [cap]; null when neither is usable.
  @visibleForTesting
  static DateTime? resetTime(Map<String, String> headers, {DateTime? now, Duration cap = const Duration(seconds: 60)}) {
    final n = now ?? DateTime.now();
    DateTime? t;
    final at = int.tryParse(headers['x-ratelimit-reset-at'] ?? '');
    if (at != null) t = DateTime.fromMillisecondsSinceEpoch(at, isUtc: n.isUtc);
    final secs = int.tryParse(headers['x-ratelimit-reset'] ?? '');
    if (t == null && secs != null) t = n.add(Duration(seconds: secs));
    if (t == null) return null;
    if (t.isBefore(n)) return n;
    final max = n.add(cap);
    return t.isAfter(max) ? max : t;
  }

  static Future<void> _paceInOrder(String host) {
    final prev = _gate[host] ?? Future<void>.value();
    final mine = prev.then((_) async {
      final hold = _holdUntil[host];
      if (hold != null) {
        final w = hold.difference(DateTime.now());
        if (!w.isNegative) await Future.delayed(w);
      }
      final l = _last[host];
      if (l != null) {
        final wait = const Duration(milliseconds: 1100) - DateTime.now().difference(l);
        if (!wait.isNegative) await Future.delayed(wait);
      }
      _last[host] = DateTime.now();
    });
    _gate[host] = mine.catchError((_) {});
    return mine;
  }

  /// Arctic Shift's overload reply: HTTP 422 (sometimes 200) with {"error": "Timeout. Maybe slow down a bit"}.
  @visibleForTesting
  static bool isSlowDown(int code, String body) =>
      (code == 422 || code == 503 || code == 200) && body.length < 400 && body.contains('slow down');

  /// [retries] > 0 also retries timeouts, network errors and 5xx with exponential backoff
  /// (used for deep account paging, where one hiccup must not stop the whole history).
  /// [queue] false skips the per-host queue and its pauses (only for the one-off Test archives ping).
  static Future<List<Map<String, dynamic>>> _getJsonList(Uri u, {bool retry429 = false, Map<String, String> extra = const {}, int retries = 0, bool retrySlow = true, bool queue = true}) async {
    final maxAttempts = retries > 0 ? retries + 1 : 2;
    for (var attempt = 0; attempt < maxAttempts; attempt++) {
      final last = attempt == maxAttempts - 1;
      Duration backoff() => Duration(seconds: (2 << attempt).clamp(2, 30));
      final queued = DateTime.now();
      if (queue) await _pace(u.host);
      final start = DateTime.now();
      // Archive pace log: every attempt, with how long it queued, how long the reply took and what came back.
      void rec(String result, {int status = 0, int rows = 0, String msg = '', int? reset}) => PaceLog.request(
            url: u, caller: _caller(), start: start, queueMs: start.difference(queued).inMilliseconds,
            replyMs: DateTime.now().difference(start).inMilliseconds, result: result, status: status, rows: rows, resetS: reset,
            message: msg).ignore();
      final http.Response r;
      try {
        r = await http.get(u, headers: {'User-Agent': _ua, 'Accept': 'application/json', ...extra}).timeout(const Duration(seconds: 20));
      } on TimeoutException {
        rec('timeout');
        if (retries > 0 && !last) { await Future.delayed(backoff()); continue; }
        throw _Unavailable('timed out', 'No response in 20 s from ${u.host}');
      } catch (e) {
        rec('network', msg: '$e');
        if (retries > 0 && !last) { await Future.delayed(backoff()); continue; }
        throw _Unavailable('network error', '$e');
      }
      final reset = int.tryParse(r.headers['x-ratelimit-reset'] ?? '');
      final slow = isSlowDown(r.statusCode, r.body);
      if (r.statusCode != 200 || slow) {
        rec(paceResult(r.statusCode, slowDown: slow), status: r.statusCode, msg: _bodySnippet(r.body), reset: reset);
      }
      final ct = r.headers['content-type'] ?? '';
      if (r.statusCode == 429) {
        // Every request to this host waits until the server's reset time (not just this one).
        final until = resetTime(r.headers) ?? DateTime.now().add(backoff());
        final h = _holdUntil[u.host];
        if (h == null || until.isAfter(h)) _holdUntil[u.host] = until;
      }
      if (r.statusCode == 429 && (retry429 || retries > 0) && !last) continue; // the next try waits for the reset
      if (r.statusCode >= 500 && retries > 0 && !last) { await Future.delayed(backoff()); continue; }
      if (isSlowDown(r.statusCode, r.body)) {
        if (!last && retrySlow) { await Future.delayed(backoff()); continue; }
        throw _Unavailable('busy (asked to slow down)', 'HTTP ${r.statusCode} from $u\n${_bodySnippet(r.body)}');
      }
      final detail = 'HTTP ${r.statusCode} from $u\n${_bodySnippet(r.body)}';
      if (r.statusCode == 429) throw _Unavailable('blocked (rate-limited)', detail);
      if (r.statusCode == 403) throw _Unavailable('blocked (HTTP 403)', detail);
      if (r.statusCode >= 500) throw _Unavailable('server error (HTTP ${r.statusCode})', detail);
      if (r.statusCode != 200) throw _Unavailable('HTTP ${r.statusCode}', detail);
      if (ct.contains('html') || r.body.trimLeft().startsWith('<')) {
        rec('html', status: 200, reset: reset);
        throw _Unavailable('blocked (HTML page instead of JSON)', detail);
      }
      final Object? j;
      try {
        j = jsonDecode(r.body);
      } on FormatException catch (e) {
        rec('bad_json', status: 200, reset: reset);
        throw _Unavailable('bad JSON', '$e\n$detail');
      }
      if (j is! Map) {
        rec('error_reply', status: 200, reset: reset);
        throw _Unavailable('unexpected response', detail);
      }
      final data = j['data'];
      // A valid empty result ("data": [] or null with no error) is NOT an outage.
      if (data == null && j['error'] == null) {
        rec('ok', status: 200, reset: reset);
        return [];
      }
      if (data is! List) {
        rec('error_reply', status: 200, msg: '${j['error'] ?? 'unexpected response'}', reset: reset);
        throw _Unavailable(j['error'] != null ? '${j['error']}' : 'unexpected response', detail);
      }
      rec('ok', status: 200, rows: data.length, reset: reset);
      return data.whereType<Map>().map((m) => Map<String, dynamic>.from(m)).toList();
    }
    throw _Unavailable('blocked (rate-limited)', 'HTTP 429 repeatedly from ${u.host}');
  }

  /// Author query, plus (Arctic Shift, no sub filter) the user's own profile subreddit `u_NAME`:
  /// profile posts whose author was later set to [deleted] are only reachable that way.
  static const _pageSize = 100;

  /// Author query, plus (Arctic Shift, no sub filter) the user's own profile subreddit `u_NAME`:
  /// profile posts whose author was later set to [deleted] are only reachable that way.
  /// Returns the merged rows and this provider's next `before` cursor (epoch seconds): the newest
  /// "oldest timestamp" among sub-queries that returned a FULL page. Using the overall oldest row
  /// would skip a gap when one sub-query reaches much further back than the other. null = exhausted.
  static Future<(List<Map<String, dynamic>>, int?)> _queryAll(ArchiveProvider p, String name, String? sub, int? before) async {
    final rows = await _query(p, name, sub, before);
    int? next = _cursorOf(rows);
    if (p == ArchiveProvider.arcticShift && sub == null) {
      try {
        final prof = await _query(p, '', 'u_$name', before);
        final ids = rows.map((r) => r['id']).toSet();
        rows.addAll(prof.where((r) => !ids.contains(r['id'])));
        final pn = _cursorOf(prof);
        if (pn != null && (next == null || pn > next)) next = pn;
      } on _Unavailable {
        // profile query is a bonus; author results still count
      }
    }
    return (rows, next);
  }

  /// Oldest timestamp of a full page (more may exist before it); null when the page was short (end).
  @visibleForTesting
  static int? cursorOfForTest(List<Map<String, dynamic>> rows) => _cursorOf(rows);

  static int? _cursorOf(List<Map<String, dynamic>> rows) {
    if (rows.length < _pageSize) return null;
    final t = rows.map(_ts).where((t) => t > 0).fold<int?>(null, (a, b) => a == null || b < a ? b : a);
    // `before` is exclusive: +1 re-reads the oldest second so posts sharing it are not skipped
    // (duplicates merge by id; the caller forces progress if a page doesn't move the cursor).
    return t == null ? null : t + 1;
  }

  static Future<List<Map<String, dynamic>>> _query(ArchiveProvider p, String name, String? sub, int? before, {bool queue = true}) {
    switch (p) {
      case ArchiveProvider.pullpush:
        return _getJsonList(Uri.https('api.pullpush.io', '/reddit/search/submission/', {
          'author': name, 'size': '100', 'sort': 'desc', 'sort_type': 'created_utc',
          'subreddit': ?sub,
          if (before != null) 'before': '$before',
        }), queue: queue, extra: ArchiveConfig.pullpushKey.value.isEmpty ? const {} : {'Authorization': 'Bearer ${ArchiveConfig.pullpushKey.value}', 'X-API-Key': ArchiveConfig.pullpushKey.value});
      case ArchiveProvider.arcticShift:
        return _getJsonList(Uri.https('arctic-shift.photon-reddit.com', '/api/posts/search', {
          if (name.isNotEmpty) 'author': name, 'limit': '100', 'sort': 'desc',
          'subreddit': ?sub,
          if (before != null) 'before': '$before',
        }), queue: queue, retry429: true, retries: 3);
    }
  }

  /// How long Test archives waits for each archive before showing "no answer".
  static Duration testTimeout = const Duration(seconds: 30);

  /// Settings 'Test archives': one small request per provider, all at once and outside the app's request
  /// queue (so a busy or paused queue can't hold it), each stopped after [testTimeout]. Returns a line each,
  /// then how far behind Arctic Shift's newest post is.
  static Future<List<String>> test({String author = 'spez', DateTime? now}) {
    final secs = testTimeout.inSeconds;
    Future<String> one(ArchiveProvider p) async {
      final sw = Stopwatch()..start();
      try {
        final rows = await _query(p, author, null, null, queue: false).timeout(testTimeout);
        return '${archiveLabels[p]}: OK (HTTP 200, ${rows.length} posts for u/$author, ${sw.elapsedMilliseconds} ms)';
      } on TimeoutException {
        return '${archiveLabels[p]}: no answer in $secs s';
      } on _Unavailable catch (e) {
        return '${archiveLabels[p]}: ${e.why}\n${e.detail}';
      } catch (e) {
        return '${archiveLabels[p]}: $e';
      }
    }
    Future<String> behind() async {
      const label = 'Arctic Shift newest post';
      try {
        final rows = await _getJsonList(Uri.https('arctic-shift.photon-reddit.com', '/api/posts/search',
            {'subreddit': 'pics', 'limit': '1', 'sort': 'desc'}), queue: false).timeout(testTimeout);
        final t = rows.isEmpty ? 0 : _ts(rows.first);
        if (t <= 0) return '$label: unknown';
        return '$label: ${behindText((now ?? DateTime.now()).difference(DateTime.fromMillisecondsSinceEpoch(t * 1000)))}';
      } on TimeoutException {
        return '$label: no answer in $secs s';
      } catch (_) {
        return '$label: unknown';
      }
    }
    return Future.wait([...ArchiveProvider.values.map(one), behind()]);
  }

  /// How old an archive's newest post is, in words.
  @visibleForTesting
  static String behindText(Duration d) {
    if (d.isNegative) d = Duration.zero;
    if (d.inHours < 1) return 'up to date (${d.inMinutes} min old)';
    if (d.inHours < 48) return '${d.inHours} h behind';
    return '${(d.inMinutes / 1440).toStringAsFixed(1)} days behind';
  }

  static int _ts(Map d) => ((d['created_utc'] ?? 0) is num) ? (d['created_utc'] as num).toInt() : int.tryParse('${d['created_utc']}') ?? 0;

  /// One page from every enabled/available archive + one live Reddit page. Returns new posts, -1 when done.
  /// The page's date filter in epoch seconds (end exclusive), set from the filters at app start.
  static ({int start, int end})? Function() window = () => null;

  static Future<int> fetchMore(String source, {bool fromStart = false}) async {
    final (name, sub) = deepParts(source);
    final (mainCur, done) = await Db.cursor(source);
    if (done && !fromStart) return -1;
    // Archive `before` cursor lives under its own key so the live Reddit cursor can keep paging
    // after the archives run out (and vice versa). Older installs stored it under [source].
    final archKey = 'arch|$source';
    var (archCur, archDone) = await Db.cursor(archKey);
    if (archCur == null && !archDone) {
      final (legacy, _) = await Db.cursor(source);
      if (int.tryParse(legacy ?? '') != null) archCur = legacy;
    }
    // Refresh (fromStart) re-reads the newest page but keeps the saved paging position.
    final keepPos = fromStart && (archCur != null || archDone);
    var before = fromStart ? null : int.tryParse(archCur ?? '');
    // A date filter whose dates the paging hasn't reached yet: ask the archives straight for those dates, with
    // their own position, so the full history's position (and so no gap in it) is untouched.
    final w = fromStart || archDone ? null : window();
    String? winKey;
    if (w != null && (before == null || before > w.end)) {
      winKey = 'arch|$source|win:${w.start}-${w.end}';
      final (wc, wd) = await Db.cursor(winKey);
      final wb = int.tryParse(wc ?? '') ?? w.end;
      if (wd || wb <= w.start) return -1;
      before = wb;
    }
    final providers = archDone && !fromStart ? <ArchiveProvider>[] : ArchiveConfig.order.value.where(ArchiveConfig.enabled.value.contains).toList();
    final byId = <String, Map<String, dynamic>>{};
    final nextPer = <int>[];
    final statuses = <ProviderStatus>[];
    // Live Reddit page and every archive host run at the same time (each host keeps its own pacing).
    // (Not for a date filter's older dates: the live listing only has the newest posts.)
    final liveF = winKey != null
        ? Future.value((<String>{}, <ProviderStatus>[], false, <Map<String, dynamic>>[]))
        : _livePage(source, name, sub, fromStart);
    liveF.then((_) {}, onError: (_) {}); // handled when awaited below; avoids an unhandled-error report meanwhile
    Future<(ArchiveProvider, List<Map<String, dynamic>>, int?, Object?)> one(ArchiveProvider p) async {
      try {
        // Cap each host so one slow or dead archive can't keep the page spinning for minutes.
        final cap = Duration(seconds: p == providers.first ? 60 : 25);
        Future<(List<Map<String, dynamic>>, int?)> run() async {
          var (rows, pNext) = await _queryAll(p, name, sub, before);
          if (rows.isEmpty && before == null && name != name.toLowerCase()) (rows, pNext) = await _queryAll(p, name.toLowerCase(), sub, before);
          return (rows, pNext);
        }
        final (rows, pNext) = await run().timeout(cap, onTimeout: () => throw _Unavailable('timed out', '${p.name} took over ${cap.inSeconds} s'));
        return (p, rows, pNext, null);
      } catch (e) {
        return (p, <Map<String, dynamic>>[], null, e);
      }
    }
    final results = await Future.wait(providers.map(one));
    for (final (p, rows0, pNext, err) in results) {
      try {
        if (err != null) throw err;
        var rows = rows0;
        // Exact (case-insensitive) author match; drops any fuzzy/partial matches.
        rows = rows.where((r) => '${r['author'] ?? ''}'.toLowerCase() == name.toLowerCase() || r['author'] == '[deleted]' ||
            '${r['subreddit'] ?? ''}'.toLowerCase() == 'u_${name.toLowerCase()}').toList();
        for (final r in rows) {
          final id = '${r['id'] ?? ''}';
          if (id.isEmpty) continue;
          byId.putIfAbsent(id, () => r..['_hobee_src'] = p.name);
        }
        if (pNext != null) nextPer.add(pNext);
        statuses.add(ProviderStatus(p, count: rows.length));
      } on _Unavailable catch (e) {
        statuses.add(ProviderStatus(p, error: e.why, detail: e.detail));
      } catch (e) {
        statuses.add(ProviderStatus(p, error: 'error', detail: '$e'));
      }
    }
    final bad0 = statuses.where((s) => !s.ok).length;
    final known = await Db.liveIds(source);
    final thin = await Db.thinIds(source);
    List<Post> build(Set<String> live, [Set<String> missing = const {}]) {
      final out = <Post>[];
      for (final r in byId.values) {
        r['_hobee_live'] = known.contains(r['id']) || live.contains(r['id']);
        if (missing.contains(r['id'])) r['_hobee_missing'] = true;
        final p = Post.fromJson(r);
        if (p != null) out.add(p);
      }
      return out;
    }
    bool fresh(Post p) => !known.contains(p.id) || thin.contains(p.id);
    // The archive's posts go in now, so the page fills while live Reddit (up to 30 s) is still being asked. Its
    // answer then marks the ones still on Reddit.
    if (byId.isNotEmpty) {
      await Db.savePosts(source, build(const {}).where(fresh).toList());
      pageSaved.value = (source: source, at: DateTime.now().microsecondsSinceEpoch);
    }
    // Live Reddit (OAuth when logged in, else the public JSON listing): marks posts still present
    // and covers very recent posts the archives haven't ingested yet.
    // Capped: a stalled Reddit/RSS/Redlib request must never keep the profile spinning.
    final (liveIds, liveStatuses, liveDone, liveRows) = await liveF.timeout(const Duration(seconds: 30),
        onTimeout: () => (<String>{}, [const ProviderStatus(null, name: 'Reddit live', error: 'timed out', detail: 'No live listing in 30 s')], false,
            const <Map<String, dynamic>>[]));
    statuses.addAll(liveStatuses);
    archiveStatus.value = statuses;
    final bad = statuses.where((s) => !s.ok).toList();
    archiveNote.value = bad.isEmpty ? null : bad.map((s) => '${s.label}: ${s.error}').join(' · ');
    if (providers.isNotEmpty && bad0 == providers.length && liveIds.isEmpty) {
      throw ArchiveError('No archive reachable: ${archiveNote.value}');
    }

    final posts = build(liveIds, missingFromLive(byId.values, liveRows));
    // Full archive JSON may replace thin RSS/Redlib copies (keeps the live flag set above).
    await Db.savePosts(source, posts.where(fresh).toList());
    // Archive cursor advances when at least one provider answered (a rate-limited PullPush must not
    // freeze paging on the same page). If every provider failed, the old cursor is kept for a retry
    // and the search is NOT marked finished.
    final archOk = statuses.where((s) => s.provider != null && s.ok).isNotEmpty;
    if (winKey != null) {
      if (archOk) {
        final next = nextPer.isEmpty ? null : nextPer.reduce((a, b) => a > b ? a : b);
        final b = before!;
        await Db.setCursor(winKey, next == null || next <= w!.start ? null : '${next >= b ? b - 1 : next}');
      }
      return posts.length;
    }
    if (keepPos) {
      // leave archive cursor as saved
    } else if (providers.isNotEmpty && archOk) {
      // Newest of each provider's full-page oldest, so no provider skips a gap (dupes merge by id).
      final next = nextPer.isEmpty ? null : nextPer.reduce((a, b) => a > b ? a : b);
      if (next != null && before != null && next >= before) {
        // Safety: a cursor that doesn't move would return the same page forever.
        await Db.setCursor(archKey, '${before - 1}');
      } else {
        await Db.setCursor(archKey, next == null ? null : '$next');
      }
      archDone = next == null;
    } else if (providers.isEmpty) {
      archDone = true;
    }
    // Whole deep source is finished only when the archives AND the live listing are exhausted.
    if (!fromStart || mainCur == null) await Db.setCursor(source, archDone && liveDone ? null : 'more');
    return posts.length;
  }

  /// Live page. Logged in: oauth.reddit.com (most reliable). Logged out, in order with fallback:
  /// Reddit public JSON -> Reddit RSS -> Redlib instance (auto-fallback across instances).
  /// All share one t3_ "after" cursor so paging continues whichever source answers.
  /// Third value: true when the live listing has no further pages (or no live source answered).
  static Future<(Set<String>, List<ProviderStatus>, bool, List<Map<String, dynamic>>)> _livePage(String source, String name, String? sub, bool fromStart) async {
    final key = 'live|$source';
    final (after, done) = await Db.cursor(key);
    if (done && !fromStart) return (<String>{}, <ProviderStatus>[], true, const <Map<String, dynamic>>[]);
    final pageAfter = (!fromStart && after != null) ? after : null;
    final logged = Auth.i.loggedIn;
    final statuses = <ProviderStatus>[];
    List<Map<String, dynamic>>? rows;
    String? next;
    String srcTag = 'reddit';
    if (logged) {
      try {
        final j = await Api.get('/user/$name/submitted', {'limit': '100', 'sort': 'new', 'after': ?pageAfter});
        rows = [for (final c in (j['data']['children'] as List)) if (c['kind'] == 't3') Map<String, dynamic>.from(c['data'])];
        next = j['data']['after'] as String?;
      } catch (_) {}
    } else {
      // Reddit refused a moment ago: its own listing and feed wait, but Redlib (a different way in, often your own
      // server) is still asked.
      final gated = LiveGate.until;
      // 1) Reddit public JSON
      if (gated == null) {
        try {
          final j = await _publicListing(name, pageAfter);
          rows = [for (final c in (j['data']['children'] as List)) if (c['kind'] == 't3') Map<String, dynamic>.from(c['data'])];
          next = j['data']['after'] as String?;
          srcTag = 'redditPublic';
          statuses.add(ProviderStatus(null, name: 'Reddit JSON', count: rows.length));
        } on _Unavailable catch (e) {
          statuses.add(ProviderStatus(null, name: 'Reddit JSON', error: e.why, detail: e.detail));
        } catch (e) {
          statuses.add(ProviderStatus(null, name: 'Reddit JSON', error: 'error', detail: '$e'));
        }
      }
      // 2) Reddit RSS
      if (gated == null && rows == null && RedlibConfig.rssEnabled.value) {
        try {
          await _pace('www.reddit.com');
          final pg = await RedditRss.page(name, pageAfter, _ua);
          rows = pg.rows;
          next = pg.after;
          srcTag = 'rss';
          statuses.add(ProviderStatus(null, name: 'Reddit RSS', count: rows.length));
        } on PublicFail catch (e) {
          statuses.add(ProviderStatus(null, name: 'Reddit RSS', error: e.why, detail: e.detail));
        } catch (e) {
          statuses.add(ProviderStatus(null, name: 'Reddit RSS', error: 'error', detail: '$e'));
        }
      }
      // 3) Redlib
      if (rows == null && RedlibConfig.enabled.value) {
        try {
          final pg = await Redlib.page(name, pageAfter, _ua);
          rows = pg.rows;
          next = pg.after;
          srcTag = 'redlib';
          statuses.add(ProviderStatus(null, name: 'Redlib (${pg.via})', count: rows.length));
        } on PublicFail catch (e) {
          statuses.add(ProviderStatus(null, name: 'Redlib', error: e.why, detail: e.detail));
        } catch (e) {
          statuses.add(ProviderStatus(null, name: 'Redlib', error: 'error', detail: '$e'));
        }
      }
    }
    if (rows == null) {
      if (LiveGate.until case final until? when !logged && !statuses.any((s) => s.label == 'Reddit JSON')) {
        // Skipped Reddit, and Redlib didn't answer either: the archives carry the page. Reported as finished, as a
        // refusal always was, so "Load all" ends when the archives do.
        return (<String>{}, [
          ProviderStatus(null, name: liveLabel, error: liveBlocked, detail: 'Skipped: Reddit refused a moment ago. Asked again after ${shortTime(until)}.'),
          ...statuses,
        ], true, const <Map<String, dynamic>>[]);
      }
      if (statuses.any((s) => s.label == 'Reddit JSON' && LiveGate.isRefusal(s.error ?? ''))) {
        LiveGate.block();
        final why = statuses.map((s) => '${s.label}: ${s.error}\n${s.detail ?? ''}').join('\n\n');
        return (<String>{}, [ProviderStatus(null, name: liveLabel, error: liveBlocked, detail: why)], true, const <Map<String, dynamic>>[]);
      }
      return (<String>{}, statuses, true, const <Map<String, dynamic>>[]);
    }
    final live = <Post>[];
    for (final d in rows) {
      if (sub != null && '${d['subreddit']}'.toLowerCase() != sub.toLowerCase()) continue;
      d['_hobee_live'] = true;
      d['_hobee_src'] = srcTag;
      if (srcTag == 'rss' || srcTag == 'redlib') d['_hobee_thin'] = true;
      final p = Post.fromJson(d);
      if (p != null) live.add(p);
    }
    // Full Reddit JSON replaces archive copies; RSS/Redlib rows are thinner, so only add ids we don't have.
    if (srcTag == 'reddit' || srcTag == 'redditPublic') {
      await Db.savePosts(source, live);
    } else {
      final known = await Db.liveIds(source);
      await Db.savePosts(source, live.where((p) => !known.contains(p.id)).toList());
    }
    if (!fromStart || after == null) await Db.setCursor(key, next);
    return (live.map((p) => p.id).toSet(), statuses, fromStart && after != null ? false : next == null, rows);
  }

  /// Newest live posts of a subreddit (Redlib: Reddit's own listing refuses Hobees on many networks). Test seam.
  @visibleForTesting
  static Future<List<Map<String, dynamic>>> Function(String sub) subLive = (sub) async => (await Redlib.subNew(sub, _ua)).rows;

  /// Subreddit page: asks Reddit's newest listing which of [posts] (the archive's newest page) are still up,
  /// marks them Live or Removed, saves them again and tells the grid. Posts the listing has that the archive
  /// doesn't yet (it can run hours or days behind) are added too, so opening a page shows its newest posts.
  /// Quietly does nothing when no listing answers. Returns how many posts it added.
  static Future<int> markSubLive(String source, String sub, List<Post> posts) async {
    if (!RedlibConfig.enabled.value) return 0;
    final List<Map<String, dynamic>> live;
    try {
      live = await subLive(sub).timeout(const Duration(seconds: 20));
    } catch (_) {
      return 0;
    }
    final ids = {for (final d in live) '${d['id']}'};
    final missing = missingFromLive([for (final p in posts) p.raw], live);
    final changed = <Post>[];
    for (final p in posts) {
      if (ids.contains(p.id)) {
        p.raw['_hobee_live'] = true;
      } else if (missing.contains(p.id)) {
        p.raw['_hobee_missing'] = true;
      } else {
        continue;
      }
      changed.add(p);
    }
    final have = {for (final p in posts) p.id, ...await Db.liveIds(source)};
    var top = 0;
    for (final p in posts) {
      final t = p.raw['created_utc'];
      if (t is num && t.toInt() > top) top = t.toInt();
    }
    var added = 0;
    for (final d in live) {
      final t = d['created_utc'];
      if (have.contains('${d['id']}') || t is! num || t.toInt() <= top) continue;
      if ('${d['subreddit']}'.toLowerCase() != sub.toLowerCase()) continue;
      final p = Post.fromJson({...d, '_hobee_live': true, '_hobee_src': 'redlib', '_hobee_thin': true});
      if (p != null) {
        changed.add(p);
        added++;
      }
    }
    if (changed.isEmpty) return 0;
    await Db.savePosts(source, changed);
    pageSaved.value = (source: source, at: DateTime.now().microsecondsSinceEpoch);
    return added;
  }

  /// Recent posts in a subreddit from Arctic Shift (no login, paced, 429 backoff). Used for account suggestions.
  static Future<List<Map<String, dynamic>>> subredditPosts(String sub, {DateTime? after, DateTime? before}) {
    String day(DateTime d) => d.toIso8601String().substring(0, 10);
    return _getJsonList(
        Uri.https('arctic-shift.photon-reddit.com', '/api/posts/search', {
          'subreddit': sub,
          'limit': '100',
          'sort': 'desc',
          if (after != null) 'after': day(after),
          if (before != null) 'before': day(before),
        }),
        retry429: true);
  }

  /// One page of a subreddit's posts, newest first, from Arctic Shift. [title] is matched server side;
  /// if the archive times out on a keyword search we retry without it and match locally.
  /// Arctic Shift keyword search keeps timing out under load; while this is in the future, skip it.
  static DateTime? _titleOffUntil;
  @visibleForTesting
  static void resetKeywordState() => _titleOffUntil = null;

  /// Page size for keyword queries: big title searches time out on the archive, smaller pages usually finish.
  static const keywordLimit = 50;

  static Future<List<Map<String, dynamic>>> subPage(String sub, {String? title, String? author, int? after, int? before}) async {
    Uri u(String? t) {
      final kw = t != null && t.isNotEmpty;
      return Uri.https('arctic-shift.photon-reddit.com', '/api/posts/search', {
        'subreddit': sub,
        'limit': kw ? '$keywordLimit' : '100',
        // Newest first is the default; asking for it explicitly makes keyword queries time out more often.
        if (!kw) 'sort': 'desc',
        if (kw) 'title': t,
        if (author != null && author.isNotEmpty) 'author': author,
        if (after != null) 'after': '$after',
        if (before != null) 'before': '$before',
      });
    }
    final keyword = title != null && title.isNotEmpty;
    final off = _titleOffUntil;
    final skipServer = keyword && off != null && DateTime.now().isBefore(off);
    try {
      if (skipServer) throw _Unavailable('keyword search unavailable');
      // A keyword query that times out server side won't succeed on retry; fall back at once.
      final rows = await _getJsonList(u(title), retry429: true, retrySlow: !keyword);
      return withPageMarker(rows, keyword ? keywordLimit : 100);
    } on _Unavailable catch (e) {
      if (!keyword) rethrow;
      if (!skipServer && e.why.startsWith('busy')) _titleOffUntil = DateTime.now().add(const Duration(minutes: 10));
      final rows = await _getJsonList(u(null), retry429: true);
      return localKeywordPage(rows, title, 100);
    }
  }

  /// Pure: keeps rows matching [query] in any searchable field (title, text, sub, author, flair, domain, link),
  /// case and accent insensitive with light typo tolerance, and tags the page so paging carries on.
  static List<Map<String, dynamic>> localKeywordPage(List<Map<String, dynamic>> rows, String query, int limit) {
    final terms = queryTerms(query);
    final kept = rows.where((r) {
      if (r['title'] == null) return false;
      final p = Post.fromJson(r);
      return p != null && textMatches(p, terms);
    }).toList();
    return _mark(kept, rows, limit);
  }

  /// Pure: adds a cursor row ('_hobee_cursor', '_hobee_full') when the server page was full, so the
  /// caller knows older pages exist even if few rows were kept.
  static List<Map<String, dynamic>> withPageMarker(List<Map<String, dynamic>> rows, int limit) => _mark([...rows], rows, limit);

  static List<Map<String, dynamic>> _mark(List<Map<String, dynamic>> kept, List<Map<String, dynamic>> rows, int limit) {
    if (rows.length < limit || rows.isEmpty) return kept;
    final oldest = rows.map(_ts).reduce((a, b) => a < b ? a : b);
    return kept..add({'_hobee_cursor': oldest, '_hobee_full': true});
  }

  /// Public user stats from Arctic Shift (_meta: karma, post/comment counts, first and last seen).
  static Future<Map?> userStats(String name) async {
    try {
      final rows = await _getJsonList(Uri.https('arctic-shift.photon-reddit.com', '/api/users/search', {'author': name, 'limit': '5'}), retry429: true);
      for (final r in rows) {
        if ('${r['author']}'.toLowerCase() == name.toLowerCase() && r['_meta'] is Map) return r['_meta'] as Map;
      }
    } catch (_) {}
    return null;
  }

  /// Subreddit name suggestions by prefix (Arctic Shift).
  static Future<List<String>> subNames(String prefix) async {
    if (prefix.length < 2) return [];
    final rows = await _getJsonList(Uri.https('arctic-shift.photon-reddit.com', '/api/subreddits/search',
        {'subreddit_prefix': prefix, 'limit': '8', 'fields': 'display_name'}));
    return [for (final r in rows) if (r['display_name'] != null) '${r['display_name']}'];
  }

  /// Marks rows found by exact name only, because the archive was too busy to list the others.
  static const partialSuggestions = '_partial';

  /// Search tab without login: users whose name starts with [prefix] (Arctic Shift), the exact name first. When
  /// the archive is still busy on the second try, only the exact name is looked up.
  static Future<List<Map<String, dynamic>>> searchUsers(String prefix) async {
    Uri u(Map<String, String> q) => Uri.https('arctic-shift.photon-reddit.com', '/api/users/search', q);
    List<Map<String, dynamic>> rows;
    try {
      rows = await _getJsonList(u({'author_prefix': prefix, 'limit': '15'}), retry429: true); // busy: asked once more
    } on _Unavailable {
      rows = await _getJsonList(u({'author': prefix, 'limit': '5'}), retry429: true, retrySlow: false);
      // Not a full answer: [partialSuggestions] tells the screen there may be more.
      if (rows.isEmpty) rethrow;
      return [for (final r in archiveUserRows(rows, prefix)) {...r, partialSuggestions: true}];
    }
    return archiveUserRows(rows, prefix);
  }

  /// Pure: Arctic Shift user rows → {name, posts, lastPost}, exact match first.
  @visibleForTesting
  static List<Map<String, dynamic>> archiveUserRows(List<Map<String, dynamic>> rows, String query) {
    int? n(Object? v) => v is num ? v.toInt() : int.tryParse('${v ?? ''}');
    final q = query.toLowerCase();
    final out = <Map<String, dynamic>>[];
    for (final r in rows) {
      final name = r['author'];
      if (name is! String || name.isEmpty || name == '[deleted]') continue;
      final meta = r['_meta'] is Map ? r['_meta'] as Map : const {};
      final row = <String, dynamic>{'name': name, 'posts': n(meta['num_posts']), 'lastPost': n(meta['last_post_at']), '_archive': true};
      name.toLowerCase() == q ? out.insert(0, row) : out.add(row);
    }
    return out;
  }

  /// Search tab without login: subreddits whose name starts with [prefix] (Arctic Shift), with Reddit's own fields.
  static Future<List<Map<String, dynamic>>> searchSubs(String prefix) async {
    final rows = await _getJsonList(
        Uri.https('arctic-shift.photon-reddit.com', '/api/subreddits/search', {'subreddit_prefix': prefix, 'limit': '15'}),
        retry429: true, retrySlow: false);
    return [for (final r in rows) if (r['display_name'] is String) r];
  }

  /// One page of a subreddit's or user's posts from Arctic Shift, newest first, optionally only posts
  /// after/before a created_utc. Paced, retries 429. Used by the Following feed.
  static Future<List<Map<String, dynamic>>> recentPosts({String? sub, String? author, int? after, int? before, int limit = 100}) => _getJsonList(
      Uri.https('arctic-shift.photon-reddit.com', '/api/posts/search', {
        'subreddit': ?sub,
        'author': ?author,
        'limit': '$limit',
        'sort': 'desc',
        if (after != null) 'after': '$after',
        if (before != null) 'before': '$before',
      }),
      retry429: true);

  /// One post by id from Arctic Shift (a shared or pasted link), null when the archive doesn't have it.
  static Future<Post?> postById(String id) async {
    final rows = await _getJsonList(Uri.https('arctic-shift.photon-reddit.com', '/api/posts/ids', {'ids': id}), retry429: true);
    for (final r in rows) {
      if ('${r['id']}' == id) return Post.fromJson(r);
    }
    return null;
  }

  /// A user's recent posts from Arctic Shift (one page). Used for suggestion previews.
  static Future<List<Map<String, dynamic>>> userPosts(String name, {int limit = 60}) => _getJsonList(
      Uri.https('arctic-shift.photon-reddit.com', '/api/posts/search', {'author': name, 'limit': '$limit', 'sort': 'desc'}),
      retry429: true);

  /// Karma from Arctic Shift's public user stats: (post, comment, total), null if unknown.
  static Future<(int, int, int)?> karma(String name) async {
    try {
      final rows = await _getJsonList(Uri.https('arctic-shift.photon-reddit.com', '/api/users/search', {'author': name, 'limit': '5'}), retry429: true);
      for (final r in rows) {
        if ('${r['author']}'.toLowerCase() != name.toLowerCase()) continue;
        final m = r['_meta'];
        if (m is! Map || m['total_karma'] == null) return null;
        int n(Object? v) => v is num ? v.toInt() : int.tryParse('$v') ?? 0;
        return (n(m['post_karma']), n(m['comment_karma']), n(m['total_karma']));
      }
    } catch (_) {}
    return null;
  }

  /// Public about.json: karma, adult profile flag, suspended. Null when Reddit blocks the read.
  static Future<({int post, int comment, int total, bool nsfw, bool suspended})?> about(String name) async {
    if (LiveGate.skip) return null;
    try {
      final u = Uri.https('www.reddit.com', '/user/$name/about.json', {'raw_json': '1'});
      await _pace(u.host);
      final r = await http.get(u, headers: {'User-Agent': _ua, 'Accept': 'application/json'}).timeout(const Duration(seconds: 12));
      if (r.statusCode == 404) return (post: 0, comment: 0, total: 0, nsfw: false, suspended: true);
      if (r.statusCode != 200 || r.body.trimLeft().startsWith('<')) return null;
      final d = (jsonDecode(r.body) as Map)['data'] as Map?;
      if (d == null) return null;
      int n(Object? v) => v is num ? v.toInt() : 0;
      final sub = d['subreddit'];
      return (
        post: n(d['link_karma']),
        comment: n(d['comment_karma']),
        total: d['total_karma'] != null ? n(d['total_karma']) : n(d['link_karma']) + n(d['comment_karma']),
        nsfw: sub is Map && sub['over_18'] == true,
        suspended: d['is_suspended'] == true,
      );
    } catch (_) {
      return null;
    }
  }

  /// Avatar from the public about.json; null when Reddit blocks or the user has none.
  static Future<String?> avatar(String name) async {
    if (LiveGate.skip) return null;
    try {
      final u = Uri.https('www.reddit.com', '/user/$name/about.json', {'raw_json': '1'});
      await _pace(u.host);
      final r = await http.get(u, headers: {'User-Agent': _ua, 'Accept': 'application/json'}).timeout(const Duration(seconds: 12));
      if (r.statusCode != 200 || r.body.trimLeft().startsWith('<')) return null;
      final d = (jsonDecode(r.body) as Map)['data'] as Map?;
      final i = '${d?['snoovatar_img'] ?? ''}'.isNotEmpty ? '${d!['snoovatar_img']}' : '${d?['icon_img'] ?? ''}';
      return i.isEmpty ? null : unesc(i);
    } catch (_) {
      return null;
    }
  }

  /// Public, logged-out read of reddit.com/user/NAME/submitted.json. If Reddit answers 403/429/HTML
  /// the source is simply reported unavailable; no workaround is attempted.
  static Future<Map> _publicListing(String name, String? after) async {
    final u = Uri.https('www.reddit.com', '/user/$name/submitted.json', {'limit': '100', 'raw_json': '1', 'sort': 'new', 'after': ?after});
    await _pace(u.host);
    final http.Response r;
    try {
      r = await http.get(u, headers: {'User-Agent': _ua, 'Accept': 'application/json'}).timeout(const Duration(seconds: 10));
    } on TimeoutException {
      throw _Unavailable('timed out', 'No response in 10 s from ${u.host}');
    } catch (e) {
      throw _Unavailable('network error', '$e');
    }
    final detail = 'HTTP ${r.statusCode} from $u\n${_bodySnippet(r.body)}';
    if (r.statusCode != 200) throw _Unavailable('unavailable (HTTP ${r.statusCode})', detail);
    if ((r.headers['content-type'] ?? '').contains('html') || r.body.trimLeft().startsWith('<')) {
      throw _Unavailable('unavailable (HTML page)', detail);
    }
    final j = jsonDecode(r.body);
    if (j is! Map || j['data'] is! Map) throw _Unavailable('unexpected response', detail);
    return j;
  }
}

/// Media availability: original URL → preview.redd.it → Wayback. Cached in SQLite.
/// Media is only reported gone on positive evidence (404/410, a known 'removed' redirect); 403/429/5xx/network errors
/// are "unsure" and the media keeps showing.
class MediaCheck {
  static final Map<String, _Job> _inflight = {};
  /// A single check never holds a slot longer than this (a slow Wayback or a stalled socket used to).
  static Duration checkTimeout = const Duration(seconds: 25);
  static const thoroughTimeout = Duration(seconds: 75);
  // Seams for tests.
  @visibleForTesting
  static http.Client Function() client = http.Client.new;
  @visibleForTesting
  static Future<String?> Function(String key) readCache = Db.mediaStatus;
  @visibleForTesting
  static Future<void> Function(String key, String result) writeCache = Db.setMediaStatus;
  @visibleForTesting
  static Future<String?> Function(String url) wayback = _wayback;
  @visibleForTesting
  static Future<String?> Function(String url) waybackIndex = _waybackIndex;
  @visibleForTesting
  static int retries = 1;
  @visibleForTesting
  static void reset() { _inflight.clear(); _waybackDown = null; gone.value = const {}; _active = 0; _waiters.clear(); }

  /// Post ids whose first image turned out to be gone everywhere (used by 'Hide gone images').
  static final gone = ValueNotifier<Set<String>>(const {});
  static void markGone(String id) {
    if (!gone.value.contains(id)) gone.value = {...gone.value, id};
  }

  // Bounded concurrency so a fast scroll doesn't fire hundreds of probes at once. Waiters are served newest first
  // (what you're looking at now) and waiters nobody wants anymore (tile scrolled away and disposed) are dropped.
  static const maxConcurrent = 6;
  static int _active = 0;
  static final List<_Waiter> _waiters = [];
  @visibleForTesting
  static int get activeSlots => _active;
  @visibleForTesting
  static int get queued => _waiters.length;

  /// For the perf samples: checks running now and waiting.
  static (int, int) get work => (_active, _waiters.length);

  static Future<T> _limit<T>(Future<T> Function() f, bool Function() wanted) async {
    if (_active >= maxConcurrent) {
      final w = _Waiter(wanted);
      _waiters.add(w);
      if (!await w.c.future) throw const SkippedCheck();
    } else {
      _active++;
    }
    try {
      return await f();
    } finally {
      _active--;
      _next();
    }
  }

  static void _next() {
    while (_active < maxConcurrent && _waiters.isNotEmpty) {
      final w = _waiters.removeLast();
      if (w.wanted()) {
        _active++; // hand the slot over before anyone else can grab it
        w.c.complete(true);
      } else {
        w.c.complete(false);
      }
    }
  }

  /// Forget a result so a tap on 'retry' really checks again.
  static Future<void> forget(Post post, MediaItem item, {bool thumb = false}) async {
    final k = _keyOf(post, item, thumb);
    _inflight.remove('$thumb|$k');
    _waybackDown = null;
    await writeCache(_cacheKey(k), '?');
    gone.value = {...gone.value}..remove(post.id);
  }

  static String _keyOf(Post post, MediaItem item, bool thumb) {
    final key = thumb ? item.thumb : item.full;
    // Never share an empty key between posts (that cached one post's result for all of them).
    return key.isNotEmpty ? key : (item.url.isNotEmpty ? item.url : 'post:${post.id}');
  }

  /// Returns a working URL, or null if the media is gone. [wanted] says whether the caller still cares (a tile
  /// that scrolled off returns false so its queued check is skipped). Fails with [WaybackDown] when no copy was
  /// found but the Wayback Machine couldn't be asked. That, timeouts and skips are never cached, so the
  /// next time the tile shows up it simply checks again.
  /// [thorough] (a tap on the tile) also searches the Wayback index, which can take half a minute.
  static Future<String?> resolve(Post post, MediaItem item, {bool thumb = false, bool thorough = false, bool Function()? wanted}) {
    final k = _keyOf(post, item, thumb);
    final id = '$thumb|$k';
    final job = _inflight[id];
    if (job != null) {
      if (wanted != null) job.wanted.add(wanted);
      return job.future;
    }
    final j = _Job();
    if (wanted != null) j.wanted.add(wanted);
    _inflight[id] = j;
    j.future = _limit(() => _resolve(post, item, k, thorough).timeout(thorough ? thoroughTimeout : checkTimeout), j.isWanted).then((u) {
      if (u == null) markGone(post.id);
      return u;
    }, onError: (Object e) {
      if (_inflight[id] == j) _inflight.remove(id);
      if (e is WaybackDown) throw e;
      // Skipped (nobody's looking), timeout or unexpected error: not proof of anything. Hand back the raw URL
      // uncached; the next tile that shows this post checks again.
      return k.startsWith('http') ? k : (item.thumb.isNotEmpty ? item.thumb : null);
    });
    j.future.ignore(); // a failure can come before a tile listens
    return j.future;
  }

  // v3: <=1.3.6 probed with a 1-byte Range request, which preview.redd.it answers with 206 even for deleted
  // images (a full GET is 404 + a grey placeholder), so dead previews were cached as working. Ignore those.
  static String _cacheKey(String k) => 'v3|$k';
  static const _gone = 'gone';

  static Future<String?> _resolve(Post post, MediaItem item, String key, bool thorough) async {
    final cached = await readCache(_cacheKey(key));
    // '' is how older versions saved gone, also when the Wayback Machine was down: check those again.
    if (cached == _gone) return null;
    if (cached != null && cached != '?' && cached.isNotEmpty) return cached;
    final cands = <String>[
      if (key.startsWith('http')) key,
      if (item.type == MediaType.image) ...[item.full, item.url, ?item.preview],
      ..._previews(post.raw),
      if (item.thumb.isNotEmpty) item.thumb,
    ].where((u) => u.startsWith('http')).toSet();
    String? ok;
    String? unsure; // network/403/429: don't call it gone, don't cache
    final c = client();
    try {
      for (final u in cands) {
        var a = await alive(u, c);
        // Network hiccup / 429 / 5xx: back off and ask once more before moving on.
        for (var t = 0; a == null && t < retries; t++) {
          await Future.delayed(Duration(milliseconds: 600 * (1 << t)));
          a = await alive(u, c);
        }
        if (a == true) { ok = u; break; }
        if (a == null) unsure ??= u;
      }
    } finally {
      c.close();
    }
    if (ok == null && unsure != null) return unsure;
    if (ok == null && cands.isEmpty) return key.startsWith('http') ? key : null;
    // Wayback: try the original upload first, then the preview it was resized from.
    final origs = {if (item.url.startsWith('http')) item.url, if (key.startsWith('http')) key, ?item.preview};
    var down = false;
    for (final w in origs) {
      if (ok != null || down) break;
      try {
        ok = await wayback(w);
      } catch (_) {
        down = true;
      }
    }
    // Then any other saved copy of the same file (another preview size or signature), from its index.
    if (ok == null && !down && thorough) {
      final found = await Future.wait(indexFiles(origs).map((f) async {
        try {
          return await waybackIndex(f);
        } catch (_) {
          down = true;
          return null;
        }
      }));
      ok = found.nonNulls.firstOrNull;
    }
    // No answer is not "no copy": don't remember the picture as gone.
    if (ok == null && down) throw const WaybackDown();
    if (ok == null) debugPrint('hobee: media gone for ${post.id} (${cands.length} candidates tried)');
    await writeCache(_cacheKey(key), ok ?? _gone);
    return ok;
  }

  /// Pure: the picture files worth looking up in the Wayback index, without their query string (at most 2). Only
  /// picture files: the index matches by prefix, so a bare page address would match unrelated things.
  @visibleForTesting
  static List<String> indexFiles(Iterable<String> urls) => {
        for (final u in urls)
          for (final b in [originalOf(u), unesc(u)])
            if (RegExp(r'^https?://[^/?]+/[^?]+\.(jpe?g|png|gif|webp)(\?|$)', caseSensitive: false).hasMatch(b)) b.split('?').first,
      }.take(2).toList();

  static Future<String?> _waybackIndex(String file) async {
    final http.Response r;
    try {
      r = await http.get(Uri.https('web.archive.org', '/cdx/search/cdx', {
        'url': file.replaceFirst(RegExp(r'^https?://'), ''),
        'matchType': 'prefix',
        'filter': ['statuscode:200', 'mimetype:image/.*'],
        'output': 'json',
        'fl': 'timestamp,original',
        'limit': '-5',
      }), headers: {'User-Agent': _ua}).timeout(const Duration(seconds: 40));
    } catch (_) {
      throw const WaybackDown();
    }
    if (waybackBusy(r.statusCode)) throw const WaybackDown();
    return r.statusCode == 200 ? fromWaybackIndex(r.body, file) : null;
  }

  /// Pure: the newest saved copy of [file] in an index reply ([header, [timestamp, original], …]), or null.
  @visibleForTesting
  static String? fromWaybackIndex(String body, String file) {
    String path(String u) => u.split('?').first.replaceFirst(RegExp(r'^https?://'), '').replaceFirst(':80/', '/');
    try {
      for (final r in (jsonDecode(body) as List).skip(1).toList().reversed) {
        if (path('${r[1]}') == path(file)) return 'https://web.archive.org/web/${r[0]}id_/${r[1]}';
      }
    } catch (_) {}
    return null;
  }

  static List<String> _previews(Map d) {
    final out = <String>[];
    try {
      final img = d['preview']['images'][0];
      out.add(unesc(img['source']['url']));
      for (final r in (img['resolutions'] as List).reversed) {
        out.add(unesc(r['url']));
      }
    } catch (_) {}
    return out.where((u) => u.startsWith('http')).toList();
  }

  /// Pure verdict for one HTTP hop. true = served, false = clearly gone, null = unsure (keep showing). Downloads
  /// use it too.
  static bool? verdict(Uri url, int code, String? location) {
    if (code == 404 || code == 410) return false;
    if (code >= 300 && code < 400) {
      final loc = location ?? '';
      if (loc.contains('removed.png') || RegExp(r'/removed(\?|$)').hasMatch(loc)) return false;
      // i.imgur.com/<id>.jpg → imgur.com/<id> (HTML page) is imgur's "no such image".
      if (url.host == 'i.imgur.com' && RegExp(r'^https?://(www\.)?imgur\.com/[A-Za-z0-9]+$').hasMatch(loc)) return false;
      return null; // caller follows other redirects
    }
    if (code >= 200 && code < 300) return true; // any served bytes count; no size heuristics
    return null; // 401/403/429/5xx: not proof it's gone
  }

  /// Plain GET whose body is dropped as soon as the status arrives. No Range header: preview.redd.it replies 206 to a
  /// ranged request even when the image is deleted (only the full GET says 404), and HEAD is often 403/405.
  /// Redirects are followed by hand so placeholders like imgur's removed.png are seen.
  @visibleForTesting
  static Future<bool?> alive(String url, [http.Client? c]) async {
    final cl = c ?? client();
    try {
      var u = Uri.parse(url);
      for (var hop = 0; hop < 4; hop++) {
        final rq = http.Request('GET', u)
          ..followRedirects = false
          ..headers.addAll({'User-Agent': _ua, 'Accept': 'image/*,video/*,*/*'});
        final s = await cl.send(rq).timeout(const Duration(seconds: 10));
        unawaited(s.stream.listen(null, cancelOnError: true).cancel().catchError((_) {}));
        final loc = s.headers['location'];
        final v = verdict(u, s.statusCode, loc);
        if (s.statusCode >= 300 && s.statusCode < 400 && v == null && loc != null) {
          u = u.resolve(loc);
          continue;
        }
        return v;
      }
      return null;
    } catch (_) {
      return null;
    } finally {
      if (c == null) cl.close();
    }
  }

  /// Pure: an answer that says nothing about whether a copy exists.
  @visibleForTesting
  static bool waybackBusy(int status) => status == 429 || status >= 500;

  /// After the Wayback Machine failed to answer, it's left alone for a minute (or until you tap a tile to retry).
  static DateTime? _waybackDown;

  static Future<String?> _wayback(String url) async {
    if (url.isEmpty) return null;
    final since = _waybackDown;
    if (since != null && DateTime.now().difference(since) < const Duration(minutes: 1)) throw const WaybackDown();
    try {
      final r = await http.get(Uri.https('archive.org', '/wayback/available', {'url': url}), headers: {'User-Agent': _ua})
          .timeout(const Duration(seconds: 10));
      if (waybackBusy(r.statusCode)) throw const WaybackDown();
      if (r.statusCode != 200) return null;
      final s = jsonDecode(r.body)['archived_snapshots']?['closest'];
      if (s == null || s['available'] != true) return null;
      // id_ suffix returns the raw archived bytes instead of the Wayback frame.
      final m = RegExp(r'^https?://web\.archive\.org/web/(\d+)/(.*)$').firstMatch('${s['url']}');
      return m == null ? '${s['url']}' : 'https://web.archive.org/web/${m.group(1)}id_/${m.group(2)}';
    } catch (_) {
      _waybackDown = DateTime.now();
      throw const WaybackDown();
    }
  }
}

/// The Wayback Machine didn't answer, so whether a picture is gone isn't known.
class WaybackDown implements Exception {
  const WaybackDown();
}

class SkippedCheck implements Exception {
  const SkippedCheck();
}

class _Waiter {
  final bool Function() wanted;
  final c = Completer<bool>();
  _Waiter(this.wanted);
}

class _Job {
  late Future<String?> future;
  final List<bool Function()> wanted = [];
  // Checks started without a [wanted] callback (tests, viewer) are always wanted.
  bool isWanted() => wanted.isEmpty || wanted.any((w) => w());
}
