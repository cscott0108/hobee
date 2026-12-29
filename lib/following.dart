import 'archive_lag.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:math' show pow;
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'app_active.dart';
import 'archive.dart';
import 'background.dart' show BackgroundRefresh;
import 'db.dart';
import 'follows.dart';
import 'models.dart';
import 'page_check.dart';
import 'pace_log.dart';
import 'public_sources.dart' show KeepFresh, PublicFail, PublicPage, Redlib, RedlibConfig;
import 'sub_search.dart' show isSubSearch, subParts;

/// Following feed (no login): every subreddit and user of a profile, merged by date.
///
/// Source key `fol:<profileId>`. Reddit's own no-login endpoints answer 403/429 and Redlib instances either
/// show a bot check or filter NSFW posts, so posts come from Arctic Shift, one paced request per subreddit or
/// user. Each call does a small batch (so the grid fills in as it goes):
///  1. refresh round: newest posts of every entry not checked in the last [freshFor], stalest first,
///     asking only for posts newer than the newest one already seen;
///  2. fill-back: entries whose loaded posts don't yet reach back [subWindow] (subreddits) or [userWindow]
///     (users) go further back, newest gap first, up to [fillPosts] posts per entry;
///  3. then, when you scroll to the end, paging back one page further per entry.
bool isFollowing(String source) => source.startsWith('fol:');
String followingKey(int profile) => 'fol:$profile';
int? followingProfile(String source) => isFollowing(source) ? int.tryParse(source.substring(4)) : null;

/// Progress line for the status bar, e.g. "Checking for newer posts: 40 of 325 · ~9 min left".
final followingStatus = ValueNotifier<String?>(null);

/// Following feed chips: 0 all, 1 posts in followed subreddits, 2 posts by followed users, 3 your top 30
/// ([Following.favouriteKeys]).
final followingKind = ValueNotifier<int>(0);

class FollowState {
  int at; // last refresh, ms since epoch (0 = never)
  int? newest, oldest; // created_utc range loaded so far
  bool done; // no older posts left
  int n; // posts loaded for this entry so far
  int quiet; // checks in a row that found nothing new
  int fails; // checks in a row that failed
  String? err; // why the last failed check failed
  int liveAt = 0; // when Redlib last read this page, and the newest post it saw (from the pass's own mark, not saved here)
  int? liveNewest;

  /// For showing: the archive and Redlib together. A page Redlib has read since the archive's last good check isn't
  /// failing, whatever the archive answered.
  int get lastChecked => liveAt > at ? liveAt : at;
  int? get lastPost => (liveNewest ?? 0) > (newest ?? 0) ? liveNewest : newest;
  int get failsNow => liveAt > at ? 0 : fails;
  FollowState({this.at = 0, this.newest, this.oldest, this.done = false, this.n = 0, this.quiet = 0, this.fails = 0, this.err});

  factory FollowState.decode(String? s) {
    if (s == null) return FollowState();
    try {
      final m = jsonDecode(s) as Map<String, dynamic>;
      return FollowState(
          at: m['at'] as int? ?? 0, newest: m['new'] as int?, oldest: m['old'] as int?, done: m['done'] == true, n: m['n'] as int? ?? 0,
          quiet: m['q'] as int? ?? 0, fails: m['f'] as int? ?? 0, err: m['e'] as String?);
    } catch (_) {
      return FollowState();
    }
  }
  String encode() => jsonEncode({'at': at, 'new': ?newest, 'old': ?oldest, 'done': done, 'n': n, if (quiet > 0) 'q': quiet, if (fails > 0) 'f': fails, 'e': ?err});
}

class Following {
  /// Requests per fetchMore call.
  static int budget = 4; // keeps one call well under the grid's 2-minute timeout, even with a cooldown
  static const freshFor = Duration(minutes: 30);
  static const maxRecheck = Duration(hours: 12);

  /// How long an entry rests after a check, learned from how active it is: by the age of its newest post
  /// (posted today: [freshFor]; this week: 2 h; this month: [maxRecheck]; then 1 day, and 1 week after six months,
  /// 2 weeks after a year: see [ageRest]), and doubled for every check in a row that found nothing new (30 min,
  /// 1 h, 2 h ...), up to [maxRecheck]. Something new resets the streak.
  ///
  /// [key] (a [Follow.key]): unless it's one of your [favourites], the rest is at least [_otherRest], so a whole
  /// round fits what the archive answers in an hour.
  static Duration recheckAfter(FollowState s, int nowMs, {String? key}) {
    var base = freshFor;
    final n = s.newest;
    if (n != null) {
      final age = Duration(milliseconds: nowMs - n * 1000);
      base = ageRest(age);
    }
    var streak = freshFor * (1 << s.quiet.clamp(0, 5));
    if (streak > maxRecheck) streak = maxRecheck;
    final d = streak > base ? streak : base;
    // Never sooner than the background refresh interval, so opening (or killing and reopening) the app checks a
    // channel no more often than the background task would.
    var floor = minRest();
    if (key != null && !_favs.contains(key) && _otherRest > floor) floor = _otherRest;
    if (floor > maxRecheck) floor = maxRecheck;
    return d < floor ? floor : d;
  }

  /// Rest by the age of an entry's newest post: the longer it's been quiet, the rarer the check.
  static Duration ageRest(Duration age) {
    if (age < const Duration(days: 1)) return freshFor;
    if (age < const Duration(days: 7)) return const Duration(hours: 2);
    if (age < const Duration(days: 30)) return maxRecheck;
    if (age < const Duration(days: 182)) return const Duration(days: 1);
    if (age < const Duration(days: 365)) return const Duration(days: 7);
    return const Duration(days: 14);
  }

  /// Entries quiet for a month or more (checked daily or rarer): they hardly use the hour's checks.
  static bool _quietFor(FollowState s, int nowMs) =>
      s.newest != null && nowMs - s.newest! * 1000 >= const Duration(days: 30).inMilliseconds;

  /// Entries checked so far by this engine (the background run reports how many it did).
  static int checksDone = 0;

  /// About how many entries one background run checks (8 minutes; pace log: ~90 with the archive's "slow down"s).
  static const checksPerRun = 90;

  /// Checks an hour: one run every Settings → Background refresh → How often (one an hour when it's off).
  /// Test seam.
  static int Function() checksPerHour = () =>
      (checksPerRun * 60 / (BackgroundRefresh.enabled.value ? BackgroundRefresh.everyMinutes.value : 60)).round();
  /// The entries you look at most keep the short rest; the others wait longer so every round can finish.
  static const favourites = 30;
  static Set<String> _favs = {};
  static Duration _otherRest = Duration.zero;
  static Set<String> get favouriteKeys => _favs;

  /// Picks the [favourites] among [follows] by [score] (higher is more viewed; 0 never counts) and the rest the
  /// others need: they share the hour's checks the favourites leave. [quiet] entries (a month or more without a
  /// post) rest a day or longer anyway, so they don't count.
  @visibleForTesting
  static void planRests(List<Follow> follows, Map<String, double> score, {Set<String> quiet = const {}}) {
    final ranked = [for (final f in follows) if ((score[f.key] ?? 0) > 0) f]
      ..sort((a, b) => score[b.key]!.compareTo(score[a.key]!));
    _favs = {for (final f in ranked.take(favourites)) f.key};
    final others = follows.where((f) => !_favs.contains(f.key) && !quiet.contains(f.key)).length;
    final cap = checksPerHour();
    // What the favourites leave (at least a third of the hour, for long intervals).
    final left = cap - _favs.length < cap / 3 ? cap / 3 : (cap - _favs.length).toDouble();
    _otherRest = others <= 0 ? Duration.zero : Duration(minutes: (others * 60 / left).ceil());
  }

  /// How much you look at each entry, from the on-device `interest` table (posts opened or downloaded, time on a
  /// user's page; fades ~2% a day). Never leaves the phone.
  static Future<Map<String, double>> viewScores() async {
    final d = await Db.db;
    final now = DateTime.now().millisecondsSinceEpoch;
    final out = <String, double>{};
    for (final r in await d.query('interest', where: "kind IN ('sub','user','author')")) {
      final kind = r['kind'] as String;
      final k = '${kind == 'sub' ? 'r' : 'u'}/${(r['key'] as String).toLowerCase()}';
      final v = (r['score'] as num).toDouble() * pow(0.98, (now - (r['updated'] as int)) / 86400000);
      out[k] = (out[k] ?? 0) + v;
    }
    return out;
  }

  static Future<void> _planRests(List<Follow> follows, Map<String, FollowState> states, int nowMs) async {
    final quiet = {for (final f in follows) if (_quietFor(states[f.key] ?? FollowState(), nowMs)) f.key};
    try {
      planRests(follows, await viewScores(), quiet: quiet);
    } catch (e) {
      planRests(follows, const {}, quiet: quiet); // no scores: the same rest for all
    }
  }

  /// Shortest rest for any channel: Settings -> Background refresh -> How often (1 hour when it's off). Test seam.
  static Duration Function() minRest =
      () => Duration(minutes: BackgroundRefresh.enabled.value ? BackgroundRefresh.everyMinutes.value : 60);

  /// A short, plain reason for a failed check (shown on the Following lists screen).
  static String failReason(Object e) {
    final t = '$e'.replaceFirst('Exception: ', '');
    final l = t.toLowerCase();
    if (l.contains('slow down') || l.contains('busy')) return 'archive asked to slow down';
    if (l.contains('429') || l.contains('rate')) return 'rate-limited';
    if (l.contains('timed out') || l.contains('timeout')) return 'timed out';
    if (l.contains('404') || l.contains('not found')) return 'not found';
    if (l.contains('network') || l.contains('socket') || l.contains('paused')) return 'no connection';
    return t.length > 60 ? '${t.substring(0, 60)}…' : t;
  }

  /// The saved check state of each entry of [profile], by [Follow.key].
  static Future<Map<String, FollowState>> statesOf(int profile) async {
    final src = followingKey(profile);
    final follows = await FollowStore.follows(profile);
    final states = {for (final f in follows) f.key: await _state(src, f)};
    await _planRests(follows, states, DateTime.now().millisecondsSinceEpoch);
    for (final f in follows) {
      final read = await _mirrorReadAt(src, f);
      if (read == null) continue;
      states[f.key]!
        ..liveAt = read.millisecondsSinceEpoch
        ..liveNewest = (await _mirrorMark(src, f))?.top;
    }
    return states;
  }

  /// When an entry is next due on its own (opening the feed or the background task), or null if never checked (or Arctic Shift is
  /// off: Redlib's passes take turns instead).
  static DateTime? nextCheck(FollowState s, int nowMs, {String? key}) =>
      s.at == 0 || archiveOff ? null : DateTime.fromMillisecondsSinceEpoch(dueAt(s, nowMs, key: key));

  /// Hour (phone time) when quiet entries are checked; set in Settings, 4 AM by default.
  static final nightHour = ValueNotifier<int>(4);
  static const _nightKey = 'followNightHour';

  static Future<void> setNightHour(int h) async {
    nightHour.value = h.clamp(0, 23);
    await (await SharedPreferences.getInstance()).setInt(_nightKey, nightHour.value);
  }

  /// '4 AM', '12 PM', '11 PM'.
  static String hourLabel(int h) => '${h % 12 == 0 ? 12 : h % 12} ${h < 12 ? 'AM' : 'PM'}';

  /// When an entry falls due: last check plus its rest. Entries quiet for a month or more wait for the next
  /// [nightHour] after that, so their checks run overnight and leave the day to active ones. Missed (phone off,
  /// background not allowed then)? They stay due and the next run takes them.
  static int dueAt(FollowState s, int nowMs, {String? key}) {
    final due = DateTime.fromMillisecondsSinceEpoch(s.at).add(recheckAfter(s, nowMs, key: key));
    if (!_quietFor(s, nowMs)) return due.millisecondsSinceEpoch;
    return nightAfter(due).millisecondsSinceEpoch;
  }

  /// The first [nightHour]:00 (local) at or after [t].
  @visibleForTesting
  static DateTime nightAfter(DateTime t) {
    final h = nightHour.value;
    var n = DateTime(t.year, t.month, t.day, h);
    if (n.isBefore(t)) n = DateTime(t.year, t.month, t.day + 1, h);
    return n;
  }

  /// A round's order: the 30 pages you look at most first, then the rest, each longest-unchecked first.
  @visibleForTesting
  static int roundOrder(Follow a, Follow b, int atA, int atB) {
    final fa = _favs.contains(a.key), fb = _favs.contains(b.key);
    if (fa != fb) return fa ? -1 : 1;
    return atA.compareTo(atB);
  }

  static final _force = <String>{};
  static final _logged = <String>{}; // sources whose round end is already in the pace log

  /// Pull-to-refresh: the next round checks every entry not checked in the last [freshFor], however quiet.
  static void forceFull(String source) => _force.add(source);
  static bool forced(String source) => _force.contains(source);
  static int pageSize = 100; // Arctic Shift maximum; fewer rows back means the entry has no older posts
  /// Refreshing an entry that already has posts only asks for this many newer ones (cheaper for the archive).
  static int refreshSize = 25;
  /// How far back a refresh round preloads on its own; older posts load when you scroll.
  static Duration subWindow = const Duration(days: 60);
  static Duration userWindow = const Duration(days: 180);
  /// Fill-back stops at this many posts per entry even if the window isn't reached (busy subreddits);
  /// scrolling still loads older ones.
  static int fillPosts = 500;
  /// Fill-back pages per entry per round (a guard: failed pages count too, so errors can't loop).
  static int fillPages = 10;
  /// Arctic Shift sets its limits by server load (its guide: "a couple requests per second" is fine) and answers
  /// "slow down" (HTTP 422) when busy, so the feed adapts: it starts at [minGap] between its requests, doubles
  /// the gap (up to [maxGap]) after every slow-down and eases back towards [minGap] after each success.
  static Duration minGap = const Duration(milliseconds: 1200);
  static Duration maxGap = const Duration(seconds: 15);
  static Duration gap = const Duration(milliseconds: 1200);

  /// Settings: two archive requests in flight at once (off by default). Drops back to one for two minutes
  /// after any slow-down.
  static final twoAtATime = ValueNotifier<bool>(false);
  static const _twoKey = 'followTwoAtATime';
  static DateTime _slowUntil = DateTime.fromMillisecondsSinceEpoch(0);

  static Future<void> loadPrefs() async {
    final sp = await SharedPreferences.getInstance();
    twoAtATime.value = sp.getBool(_twoKey) ?? false;
    nightHour.value = (sp.getInt(_nightKey) ?? 4).clamp(0, 23);
  }

  static Future<void> setTwoAtATime(bool on) async {
    twoAtATime.value = on;
    PaceLog.marker('setting', 'two_at_a_time=$on').ignore();
    await (await SharedPreferences.getInstance()).setBool(_twoKey, on);
  }

  /// Requests in flight per batch right now.
  static int get inFlight => twoAtATime.value && DateTime.now().isAfter(_slowUntil) ? 2 : 1;
  static DateTime? _last;

  /// Next gap after a request: doubled after a slow-down, 20 % shorter after a success, within the limits.
  static Duration nextGap(Duration g, {required bool busy}) {
    final ms = busy ? g.inMilliseconds * 2 : (g.inMilliseconds * 0.8).round();
    return Duration(milliseconds: ms.clamp(minGap.inMilliseconds, maxGap.inMilliseconds));
  }

  /// Bumps when posts were saved (the grid reloads from the database).
  static final version = ValueNotifier<int>(0);

  /// Posts a list's follows still cover: a followed subreddit's posts, or a followed user's posts.
  static bool Function(Post p) _covered(List<Follow> fs) {
    final subs = {for (final x in fs) if (x.kind == FollowKind.sub) x.name.toLowerCase()};
    final users = {for (final x in fs) if (x.kind == FollowKind.user) x.name.toLowerCase()};
    return (p) => subs.contains(p.subreddit.toLowerCase()) || users.contains(p.author.toLowerCase());
  }

  /// One-time clean-up per list: posts of follows removed before unfollowing dropped them (1.6.x).
  static Future<void> pruneOnce(int profile) async {
    final sp = await SharedPreferences.getInstance();
    final k = 'folPruned:$profile';
    if (sp.getBool(k) ?? false) return;
    final fs = await FollowStore.follows(profile);
    if (fs.isEmpty) return;
    final n = await Db.prunePosts(followingKey(profile), _covered(fs));
    await sp.setBool(k, true);
    if (n > 0) version.value++;
  }

  /// Unfollow [f] in [profile]: its saved posts leave the list too, except posts another follow still covers
  /// (a followed user's post in a followed subreddit stays while either is followed).
  static Future<int> unfollow(int profile, Follow f) async {
    await FollowStore.remove(profile, f);
    final n = await Db.dropPostsOf(followingKey(profile), f.name,
        byAuthor: f.kind == FollowKind.user, keep: _covered(await FollowStore.follows(profile)));
    version.value++;
    return n;
  }

  /// A user or subreddit page was opened in Deep Search. If a running refresh round still has it to check, it
  /// moves to the front. The page shows at once what your Following lists saved for it that it doesn't have yet:
  /// everything on its first visit, the posts newer than its own newest after that; the archive and Redlib then
  /// add newer and older posts as usual (only once the saved posts are indexed: a full scan would cost more than
  /// it saves). Returns posts copied.
  static Future<int> channelOpened(String source) async {
    String? author, sub;
    if (isDeep(source)) {
      (author, sub) = deepParts(source);
    } else if (isSubSearch(source)) {
      final p = subParts(source);
      if (p.q.trim().isNotEmpty) return 0; // a search inside the subreddit: its own results only
      sub = p.sub;
      author = p.author.isEmpty ? null : p.author;
    } else {
      return 0;
    }
    bump(author: author, sub: sub);
    if (!Db.channelsReady) return 0;
    final top = await Db.count(source) > 0 ? await Db.newest(source) : null;
    final posts = await Db.followedChannel(author: author, sub: sub, after: top);
    if (posts.isEmpty) return 0;
    await Db.savePosts(source, posts);
    return posts.length;
  }

  /// How long after Following checked a channel its page doesn't check again on its own when opened.
  static const pageFresh = Duration(minutes: 15);

  /// When Following last read the newest posts of [source]'s channel (a user or subreddit page you follow in the
  /// list shown), if that was under [pageFresh] ago; null otherwise. With Redlib on, only a Redlib read counts (a
  /// Redlib pass, or the page's own refresh, which asks Redlib too; the archive can be days behind); with Redlib
  /// off, the archive round.
  static Future<DateTime?> checkedRecently(String source, {DateTime? now}) async {
    String? author, sub;
    if (isDeep(source)) {
      (author, sub) = deepParts(source);
    } else if (isSubSearch(source)) {
      final p = subParts(source);
      if (p.q.trim().isNotEmpty) return null;
      sub = p.sub;
      author = p.author.isEmpty ? null : p.author;
    } else {
      return null;
    }
    if ((author == null) == (sub == null) || (author ?? sub)!.isEmpty) return null;
    final f = author != null ? Follow(FollowKind.user, author) : Follow(FollowKind.sub, sub!);
    final pid = FollowStore.active.value;
    if (pid == null || !(await FollowStore.follows(pid)).contains(f)) return null;
    final src = followingKey(pid);
    final DateTime? at;
    if (RedlibConfig.enabled.value) {
      final pass = await _mirrorReadAt(src, f);
      final page = int.tryParse((await Db.cursor('pageread|${_unitKey(src, f)}')).$1 ?? '');
      final pageAt = page == null ? null : DateTime.fromMillisecondsSinceEpoch(page);
      at = pass == null || (pageAt != null && pageAt.isAfter(pass)) ? pageAt : pass;
    } else {
      final s = await _state(src, f);
      at = s.at == 0 ? null : DateTime.fromMillisecondsSinceEpoch(s.at);
    }
    if (at == null) return null;
    final age = (now ?? DateTime.now()).difference(at);
    return age.isNegative || age > pageFresh ? null : at;
  }

  /// A page you follow just read its newest posts from the archive (opened, or refreshed at the top): that counts
  /// as the channel's check. Posts newer than your Following list had are added to it, and with something new the
  /// channel goes back to its normal rest (set by its newest post); with nothing new only the last-check time
  /// moves, without lengthening its rest. Returns posts added.
  static Future<int> pageChecked(String source, {DateTime? now}) async {
    String? author, sub;
    if (isDeep(source)) {
      (author, sub) = deepParts(source);
    } else if (isSubSearch(source)) {
      final p = subParts(source);
      if (p.q.trim().isNotEmpty) return 0;
      sub = p.sub;
      author = p.author.isEmpty ? null : p.author;
    } else {
      return 0;
    }
    if ((author == null) == (sub == null) || (author ?? sub)!.isEmpty) return 0; // a user inside a subreddit: not one channel
    final f = author != null ? Follow(FollowKind.user, author) : Follow(FollowKind.sub, sub!);
    final pid = FollowStore.active.value;
    if (pid == null || !(await FollowStore.follows(pid)).contains(f)) return 0;
    final src = followingKey(pid);
    // The page asked Redlib for its newest posts too: for [checkedRecently] that's as good as a Redlib pass.
    if (RedlibConfig.enabled.value) await Db.setCursor('pageread|${_unitKey(src, f)}', '${(now ?? DateTime.now()).millisecondsSinceEpoch}');
    final s = await _state(src, f);
    if (s.at == 0 || s.newest == null) return 0; // never checked: its first check fills it the usual way
    final fresh = (await Db.loadPage(source, limit: pageSize)).where((p) => p.created > s.newest!).toList();
    if (fresh.isNotEmpty) {
      await Db.savePosts(src, fresh);
      s.newest = fresh.map((p) => p.created).reduce((a, b) => a > b ? a : b);
      s.n += fresh.length;
      s.quiet = 0;
      version.value++;
    }
    s.at = (now ?? DateTime.now()).millisecondsSinceEpoch;
    s.fails = 0;
    s.err = null;
    await _save(src, f, s);
    // A running round doesn't check it again.
    final q = _round[src];
    if (q != null && q.any((x) => x.key == f.key)) {
      q.removeWhere((x) => x.key == f.key);
      final c = _checked[src];
      if (c != null) _checked[src] = (c.$1 + 1, c.$2, c.$3);
    }
    return fresh.length;
  }

  /// The channel the refresher is checking right now ([Follow.key]), or null.
  static final checking = ValueNotifier<String?>(null);

  /// The last channel check: its key, new posts, the pictures and videos in them, and why it failed (or null).
  static final lastCheck = ValueNotifier<({String key, int posts, int media, String? error})?>(null);

  /// Whether [key] is still waiting in [source]'s refresh round.
  static bool queued(String source, String key) => _round[source]?.any((f) => f.key == key) ?? false;

  /// A search on a Following list names one of its channels ("sampleuserone", "r/name" or "u/name"): check that
  /// channel next, even if it isn't due, so the search shows its newest posts. Returns the channel, or null.
  static Future<Follow?> searchedFor(String source, String query) async {
    final pid = followingProfile(source);
    if (pid == null) return null;
    final q = query.trim().toLowerCase();
    final m = RegExp(r'^/?([ru])/([a-z0-9_-]+)$').firstMatch(q) ?? RegExp(r'^()([a-z0-9_-]{3,})$').firstMatch(q);
    if (m == null) return null;
    final kind = m.group(1), name = m.group(2)!;
    final f = (await FollowStore.follows(pid)).where((x) =>
        x.name.toLowerCase() == name &&
        (kind == null || kind.isEmpty || (kind == 'r') == (x.kind == FollowKind.sub))).firstOrNull;
    if (f == null) return null;
    final queue = _round.putIfAbsent(source, () => []);
    queue.removeWhere((x) => x.key == f.key);
    queue.insert(0, f);
    _checked.putIfAbsent(source, () => (0, 0, 0));
    _retried.putIfAbsent(source, () => {});
    _filled.putIfAbsent(source, () => {});
    FollowingRefresher.start(source);
    return f;
  }

  /// Moves the follow for [author] (or else subreddit [sub]) to the front of every running refresh round.
  static void bump({String? author, String? sub}) {
    final kind = author != null ? FollowKind.user : FollowKind.sub;
    final name = (author ?? sub)?.toLowerCase();
    if (name == null) return;
    for (final q in _round.values) {
      final i = q.indexWhere((f) => f.kind == kind && f.name.toLowerCase() == name);
      if (i > 0) q.insert(0, q.removeAt(i));
    }
  }

  // One fetch at a time: the refresher, the grid and the background task share the archive's rate limit.
  static Future<void> _lock = Future<void>.value();
  static Future<T> _locked<T>(Future<T> Function() f) {
    final prev = _lock;
    final done = Completer<void>();
    _lock = done.future;
    return prev.then((_) => f()).whenComplete(done.complete);
  }

  // Subreddits / users of each profile, lower-case, for the Following chips.
  static final _sets = <int, (Set<String>, Set<String>)>{};

  static Future<void> loadSets(int pid) async {
    final fs = await FollowStore.follows(pid);
    _sets[pid] = (
      {for (final f in fs) if (f.kind == FollowKind.sub) f.name.toLowerCase()},
      {for (final f in fs) if (f.kind == FollowKind.user) f.name.toLowerCase()},
    );
    final src = followingKey(pid);
    await _planRests(fs, {for (final f in fs) f.key: await _state(src, f)}, DateTime.now().millisecondsSinceEpoch);
  }

  /// Applies the Following chips: posts made in a followed subreddit, or by a followed user.
  static List<Post> applyKind(List<Post> posts, String source) {
    final k = followingKind.value;
    final sets = _sets[followingProfile(source) ?? -1];
    if (k == 0 || sets == null) return posts;
    if (k == 3) {
      return posts
          .where((p) => _favs.contains('r/${p.subreddit.toLowerCase()}') || _favs.contains('u/${p.author.toLowerCase()}'))
          .toList();
    }
    final (subs, users) = sets;
    return k == 1
        ? posts.where((p) => subs.contains(p.subreddit.toLowerCase())).toList()
        : posts.where((p) => users.contains(p.author.toLowerCase())).toList();
  }

  /// One page of an entry from Arctic Shift. Test seam.
  static Future<List<Map<String, dynamic>>> Function(Follow f, {int? after, int? before, int limit}) fetchPage = _arctic;

  // Background work: the page you're looking at gets the archive first.
  static Future<List<Map<String, dynamic>>> _arctic(Follow f, {int? after, int? before, int limit = 100}) => Archive.background(() => Archive.recentPosts(
      sub: f.kind == FollowKind.sub ? f.name : null, author: f.kind == FollowKind.user ? f.name : null, after: after, before: before, limit: limit));

  static Future<List<Map<String, dynamic>>> _paced(Follow f, {int? after, int? before, required int limit}) async {
    PaceLog.gapMs = gap.inMilliseconds;
    PaceLog.inFlight = inFlight;
    await AppActive.wait(); // the round goes on when you come back, not while Hobees is in the background
    await PageLoad.wait(); // a user or subreddit page you opened goes first
    final l = _last;
    if (l != null) {
      final wait = gap - DateTime.now().difference(l);
      if (!wait.isNegative) await Future.delayed(wait);
    }
    try {
      final r = await fetchPage(f, after: after, before: before, limit: limit);
      gap = nextGap(gap, busy: false);
      return r;
    } catch (e) {
      if (_busy(e)) {
        gap = nextGap(gap, busy: true);
        _slowUntil = DateTime.now().add(const Duration(minutes: 2));
      }
      rethrow;
    } finally {
      _last = DateTime.now();
    }
  }

  static bool _busy(Object e) => RegExp(r'slow down|busy|rate|429|timed out|timeout', caseSensitive: false).hasMatch('$e');

  /// The archive's own server failed (HTTP 5xx, e.g. Cloudflare's 530 when it can't reach Arctic Shift): not the
  /// page's fault.
  static bool _serverDown(Object e) => RegExp(r'server error|HTTP 5\d\d').hasMatch('$e');

  /// After this many server errors in a row the archive counts as down: the round stops, the pages it didn't
  /// get to stay due (the next refresh checks them first), and your Redlib fills in the newest posts.
  static int outageAfter = 5;

  /// The archive's HTTP status while it is down ('530'), or null. Cleared by its next good answer.
  static final archiveDown = ValueNotifier<String?>(null);
  static var _downInRow = 0;

  /// Arctic Shift switched off (Settings → Deep profile archives): Following doesn't ask it, and your Redlib keeps
  /// the newest posts coming.
  static bool get archiveOff => !ArchiveConfig.enabled.value.contains(ArchiveProvider.arcticShift);

  /// No archive to ask right now: down, or switched off.
  static bool get noArchive => archiveDown.value != null || archiveOff;
  static final _waiting = <String, int>{}; // source -> pages left for the archive to come back, this round
  static final _retried = <String, Set<String>>{}; // source -> entries already retried this round
  static final _lastTry = <String, Set<String>>{}; // source -> entries given their last, paused try this round
  /// Wait before an entry's last try in a round, after it failed twice while the archive was busy. Test seam.
  static Duration retryPause = const Duration(minutes: 2);

  static final _round = <String, List<Follow>>{}; // source -> entries still to refresh this round
  static final _checked = <String, (int, int, int)>{}; // source -> (checked, total, failed) this round
  static final _filled = <String, Map<String, int>>{}; // source -> fill-back pages used per entry this round
  static final _filling = <String, bool>{}; // source -> fill-back still has work this round

  /// Oldest created_utc (seconds) the round preloads for [f].
  static int horizon(Follow f, int nowMs) =>
      (nowMs - (f.kind == FollowKind.sub ? subWindow : userWindow).inMilliseconds) ~/ 1000;

  static String _unitKey(String source, Follow f) => '$source|${f.key}';

  static Future<FollowState> _state(String source, Follow f) async => FollowState.decode((await Db.cursor(_unitKey(source, f))).$1);
  static Future<void> _save(String source, Follow f, FollowState s) => Db.setCursor(_unitKey(source, f), s.encode());

  /// True once a refresh round was started for [source] this session.
  static bool started(String source) => _round.containsKey(source);

  // ---- Mirror fallback: while the archive is behind, the top pages' newest posts come from a Redlib mirror. ----

  /// At most this many pages (your most-viewed ones) are asked.
  static int mirrorMax = favourites;

  /// Per page, at most this many listing pages (25 posts each) are read in one pass, going back until the posts
  /// reach the archive's newest one. Later passes start where the last one stopped, so they mostly need one.
  static const mirrorDepth = 6;

  /// Your own Redlib with Keep fresh on "Favourites + rotation": this many of your other pages a pass, taking
  /// turns through the whole list. Test seam.
  static int mirrorSlice = 40;

  /// Listing pages read back per pass for those other pages (your favourites get [mirrorDepth]).
  static const mirrorRestDepth = 2;

  /// Your own instance with Fast catch-up on: the pause while your favourites are catching up (the normal one
  /// for your own instance is twice [mirrorGap]). Test seam.
  static Duration mirrorFastGap = const Duration(seconds: 3);

  /// Pause between mirror requests, so one volunteer-run mirror isn't hammered.
  static Duration mirrorGap = const Duration(seconds: 5);

  /// After the mirror says "too many requests" (HTTP 429): wait this long, and double the pause for the rest of
  /// the pass.
  static Duration mirrorSlow = const Duration(minutes: 1);

  /// At most one mirror pass per list this often.
  static Duration mirrorEvery = const Duration(minutes: 30);

  /// Stop the pass after this many failures in a row (the mirror is refusing).
  static const mirrorGiveUp = 3;

  /// One listing page of a page you follow from a mirror: the newest, or the one after post [after]. Test seam.
  @visibleForTesting
  static Future<PublicPage> Function(Follow f, String? after) mirrorPage = (f, after) =>
      f.kind == FollowKind.sub ? Redlib.subNew(f.name, hobeesUserAgent, after: after) : Redlib.page(f.name, after, hobeesUserAgent);

  static final _mirrorAt = <String, DateTime>{};
  static final _mirrorDue = <String>{};

  /// Rounds started by a pull-down: their Redlib pass doesn't wait for [mirrorEvery].
  static final _forcedRound = <String>{};

  /// Listing pages a Redlib pass has read in this process (with [checksDone], whether a run read anything).
  static int mirrorPagesRead = 0;

  /// When the last mirror pass for [source] ran, saved so the background task (its own isolate) sees it too.
  static Future<void> _loadMirrorAt(String source) async {
    await _unfinishedIn(source) ? _unfinished.add(source) : _unfinished.remove(source);
    final v = int.tryParse((await Db.cursor('mirror_at|$source')).$1 ?? '');
    if (v != null) {
      final t = DateTime.fromMillisecondsSinceEpoch(v);
      if (_mirrorAt[source] == null || t.isAfter(_mirrorAt[source]!)) _mirrorAt[source] = t;
    }
  }

  /// What earlier passes read of one page without a break: posts from [bottom] up to [top] (created_utc), and
  /// [bottomId], the oldest of them, to carry on below it.
  static Future<({int top, int bottom, String bottomId})?> _mirrorMark(String source, Follow f) async {
    final v = (await Db.cursor('mirror|${_unitKey(source, f)}')).$1;
    if (v == null) return null;
    try {
      final m = jsonDecode(v) as Map;
      return (top: m['t'] as int, bottom: m['b'] as int, bottomId: m['id'] as String);
    } catch (_) {
      return null;
    }
  }

  static Future<void> _setMirrorMark(String source, Follow f, int top, int bottom, String bottomId) =>
      Db.setCursor('mirror|${_unitKey(source, f)}',
          jsonEncode({'t': top, 'b': bottom, 'id': bottomId, 'at': DateTime.now().millisecondsSinceEpoch}));

  /// When a Redlib pass last read [f]'s newest posts (null: never, or before passes kept the time).
  static Future<DateTime?> _mirrorReadAt(String source, Follow f) async {
    final v = (await Db.cursor('mirror|${_unitKey(source, f)}')).$1;
    try {
      final at = v == null ? null : (jsonDecode(v) as Map)['at'];
      return at is int ? DateTime.fromMillisecondsSinceEpoch(at) : null;
    } catch (_) {
      return null;
    }
  }

  /// Whether [source] should get a mirror pass now: the archive is behind, Redlib is on, and the last pass was
  /// over [mirrorEvery] ago (or you pulled down ([force]), or a catch-up is waiting on your own instance, which
  /// doesn't wait).
  @visibleForTesting
  static bool mirrorWanted(String source, {DateTime? now, bool force = false}) {
    final d = ArchiveLag.behind.value;
    final behind = noArchive || (d != null && d >= ArchiveLag.threshold);
    if (!behind || !RedlibConfig.enabled.value) return false;
    if (_unfinished.contains(source)) return true;
    if (force) return true; // you pulled down: Redlib is where the newest posts come from, so ask it now
    if (RedlibConfig.own && RedlibConfig.catchUpOnce.value) return true;
    final last = _mirrorAt[source];
    return last == null || (now ?? DateTime.now()).difference(last) >= mirrorEvery;
  }

  /// " · ~N min left" for a mirror pass that has finished [done] of [total] pages in [elapsed]. Until a few pages
  /// are done: the pace [gap] and about 1.5 requests a page; then the real time a page has taken so far.
  @visibleForTesting
  static String mirrorLeft({required int done, required int total, required Duration elapsed, required Duration gap}) {
    final left = total - done;
    if (left <= 0) return '';
    final perPage = done >= 3 ? elapsed.inMilliseconds / done : gap.inMilliseconds * 1.5 + 500;
    final mins = left * perPage / 60000;
    return mins < 1 ? ' · <1 min left' : ' · ~${mins.ceil()} min left';
  }

  /// True once after a round end that asked for a mirror pass (the refresher then calls [mirrorTop]).
  static bool takeMirrorTurn(String source) => _mirrorDue.remove(source);

  /// Asks the mirror for the newest posts of your top pages (most viewed; the most recently active ones when
  /// nothing has been viewed yet), one request at a time with [mirrorGap] between, and saves them like archive
  /// posts. Each page is read back until its posts reach the archive's newest one (at most [mirrorDepth] listing
  /// pages a pass), skipping what earlier passes already read. Stops early at [until] or when [keepGoing] says
  /// so (the background task's time limit, Hobees being opened). Returns how many posts it saved.
  /// The app's Redlib pass marks itself running (refreshed on every request), so a background run doesn't ask your
  /// Redlib for the same pages at the same time. A mark not refreshed within [appPassFresh] is a pass that ended
  /// without clearing it (Hobees closed): ignored.
  @visibleForTesting
  static Duration appPassFresh = const Duration(minutes: 3);
  static String _runKey(String source) => 'mirrorRunning|$source';

  static Future<void> _markAppPass(String source, bool on) async {
    final sp = await SharedPreferences.getInstance();
    on ? await sp.setInt(_runKey(source), DateTime.now().millisecondsSinceEpoch) : await sp.remove(_runKey(source));
  }

  /// Background task: whether the app's own Redlib pass for [source] is running now.
  @visibleForTesting
  static Future<bool> appPassRunning(String source) async {
    final sp = await SharedPreferences.getInstance();
    await sp.reload();
    final t = sp.getInt(_runKey(source));
    return t != null && DateTime.now().millisecondsSinceEpoch - t < appPassFresh.inMilliseconds;
  }

  /// The app's last Redlib pass stopped because Hobees left the screen: [mirrorStillWanted] says whether to go on.
  static bool leftMidPass = false;
  static final _passDone = <String>{}; // the pages it had read, so going on doesn't ask for them again

  /// Sources with a pass that was started and not finished: the next one doesn't wait [mirrorEvery], whoever runs it
  /// (saved, so the background run taking over from the app knows).
  static final _unfinished = <String>{};
  static Future<bool> _unfinishedIn(String source) async => (await Db.cursor('mirror_unfinished|$source')).$1 == '1';

  /// Back on screen after [leftMidPass]: false when a background run has done a whole pass meanwhile.
  static Future<bool> mirrorStillWanted(String source) async {
    // A background run stops by itself once Hobees is open: let it, so its place is saved.
    final sp = await SharedPreferences.getInstance();
    for (var i = 0; i < 20; i++) {
      await sp.reload();
      if (sp.getInt(BackgroundRefresh.runningKey) == null) break;
      await Future<void>.delayed(leftPoll);
    }
    return _unfinishedIn(source);
  }
  @visibleForTesting
  static Duration leftPoll = const Duration(seconds: 1);

  /// Why Redlib is asked, at the start of the status line.
  static String get mirrorLead => archiveOff
      ? 'Arctic Shift is off'
      : archiveDown.value != null
          ? 'Arctic Shift is down (HTTP ${archiveDown.value})'
          : 'Archive is behind';

  /// [resume]: goes on with a pass that [leftMidPass] cut short, without the pages it had read.
  static Future<int> mirrorTop(String source, {DateTime? now, DateTime? until, Future<bool> Function()? keepGoing, bool resume = false}) async {
    final pid = followingProfile(source);
    if (pid == null) return 0;
    final lead = mirrorLead;
    // Told to stop before asking anything (Hobees is open while the background task runs): not a pass, so it
    // doesn't hold off the next one for [mirrorEvery].
    if (keepGoing != null && !await keepGoing()) return 0;
    final bg = PaceLog.inBackgroundTask;
    if (bg && await appPassRunning(source)) {
      // The app's pass is going through your Redlib right now: this run leaves those pages to it.
      PaceLog.marker('mirror', 'skipped=app_pass').ignore();
      return 0;
    }
    // Hobees leaving the screen ends the app's pass at once, also in the middle of a wait: Android closes an app that
    // keeps working in the background. The background run started on leaving finds the pages free.
    final left = Completer<void>();
    void onLeave() {
      if (AppActive.on.value || left.isCompleted) return;
      left.complete();
      _markAppPass(source, false).ignore();
    }
    if (!bg) {
      leftMidPass = false;
      AppActive.on.addListener(onLeave);
      onLeave();
    }
    final started = now ?? DateTime.now();
    final before = (await Db.cursor('mirror_at|$source')).$1;
    _mirrorAt[source] = started;
    await Db.setCursor('mirror_at|$source', '${started.millisecondsSinceEpoch}');
    _unfinished.add(source);
    await Db.setCursor('mirror_unfinished|$source', '1');
    final follows = await FollowStore.follows(pid);
    var top = [for (final f in follows) if (_favs.contains(f.key)) f];
    if (top.isEmpty) {
      final newest = {for (final f in follows) f.key: (await _state(source, f)).newest ?? 0};
      top = [...follows]..sort((a, b) => newest[b.key]!.compareTo(newest[a.key]!));
    }
    top = top.take(mirrorMax).toList();
    // Your own instance can do more than the top pages (Settings → Redlib → Keep fresh): the others take turns,
    // in a fixed order, starting where the last pass stopped. Catch up once: every page this pass only.
    final once = RedlibConfig.own && await RedlibConfig.catchUpPending();
    final keep = !RedlibConfig.own ? KeepFresh.favourites : (once ? KeepFresh.all : RedlibConfig.keepFresh.value);
    final inTop = {for (final f in top) f.key};
    final others = keep == KeepFresh.favourites
        ? <Follow>[]
        : ([for (final f in follows) if (!inTop.contains(f.key)) f]..sort((a, b) => a.key.compareTo(b.key)));
    var start = 0;
    if (others.isNotEmpty) {
      final from = (await Db.cursor('mirror_next|$source')).$1;
      if (from != null) start = others.indexWhere((f) => f.key.compareTo(from) >= 0);
      if (start < 0) start = 0;
    }
    if (!resume) _passDone.clear();
    final restDone = _passDone.where((k) => !inTop.contains(k)).length;
    final restCount = ((keep == KeepFresh.all || others.length < mirrorSlice ? others.length : mirrorSlice) - restDone).clamp(0, others.length);
    final pages = [for (final f in top) if (!_passDone.contains(f.key)) f, for (var k = 0; k < restCount; k++) others[(start + k) % others.length]];
    final readBefore = _passDone.length; // going on with a cut pass: the ring goes on too
    String? nextKey; // the page the next pass starts the rotation at
    var added = 0, inRow = 0, i = 0, requests = 0, slowed = 0;
    final took = Stopwatch()..start(); // for the time-left estimate
    // Your own instance asks Reddit from your home connection: half the pace of a public one. With Fast
    // catch-up on, 3 s while your favourites are catching up (the last pass had to go back on some of them).
    final ownGap = mirrorGap * 2;
    // Catch up once is a full catch-up: always at the fast pace when Fast catch-up is on.
    var fast = RedlibConfig.own && RedlibConfig.fastCatchUp.value && (once || (await Db.cursor('mirror_caught|$source')).$1 != '1');
    // Caught up, in the background: a run has 8 minutes, and at the normal pace that is only about 45 of 70 pages, so
    // the rotation fell behind. With Fast catch-up on it goes at a public instance's pace, which fits them.
    final bgPace = RedlibConfig.own && RedlibConfig.fastCatchUp.value && !fast && bg;
    var gap = RedlibConfig.own ? (fast ? mirrorFastGap : (bgPace ? mirrorGap : ownGap)) : mirrorGap, stopped = false, down = false;
    final gap0 = gap;
    var deep = false, fastOff = false; // a favourite needed more than one listing page; a 429 turned Fast catch-up off
    var why = ''; // the last failure, for the pace log (instance hosts and reasons only, no page names)
    var yielded = ''; // a background run that stopped for the app's pass, or because the app finished Catch up once
    Future<bool> mayAsk() async {
      if (until != null && DateTime.now().isAfter(until)) return false;
      if (keepGoing != null && !await keepGoing()) return false;
      if (bg) {
        if (await appPassRunning(source)) {
          yielded = 'app_pass';
          return false;
        }
        if (once && !await RedlibConfig.catchUpPending()) {
          yielded = 'caught_up_elsewhere';
          return false;
        }
      } else {
        if (left.isCompleted) return false;
        await _markAppPass(source, true);
      }
      if (requests > 0) await Future.any([Future<void>.delayed(gap), left.future]);
      if (!bg && !left.isCompleted && PageLoad.busy) {
        // A user or subreddit page you opened loads first; then this pass goes on from here.
        took.stop(); // the pause doesn't count in the time-left estimate
        await Future.any([PageLoad.wait(), left.future]);
        took.start();
        if (keepGoing != null && !await keepGoing()) return false;
        if (!left.isCompleted) await _markAppPass(source, true);
      }
      if (left.isCompleted) return false;
      requests++;
      return true;
    }

    for (final f in pages) {
      if (inRow >= mirrorGiveUp || stopped || down) break;
      i++;
      final rest = !inTop.contains(f.key);
      // The archive has everything up to its newest post; below that the mirror isn't needed.
      final floor = (await _state(source, f)).newest ?? 0;
      var mark = await _mirrorMark(source, f);
      if (mark != null && mark.top < floor) mark = null; // stale: the archive passed it
      int? top0, bottom;
      String? bottomId, after;
      for (var depth = 1; depth <= (rest ? mirrorRestDepth : mirrorDepth); depth++) {
        if (!await mayAsk()) {
          stopped = true;
          break;
        }
        if (depth > 1 && !rest) deep = true;
        FollowingRefresher.progress.value = (readBefore + i - 1) / (readBefore + pages.length);
        followingStatus.value = '${once ? '$lead · catching up: $i of ${pages.length} pages through your Redlib' : '$lead · newest posts from a Redlib mirror: $i of ${pages.length}'}'
            '${depth > 1 ? ' (going back, page $depth)' : ''}'
            '${mirrorLeft(done: i - 1, total: pages.length, elapsed: took.elapsed, gap: gap)}';
        PublicPage pg;
        try {
          pg = await mirrorPage(f, after);
          inRow = 0;
          mirrorPagesRead++;
        } catch (e) {
          why = e is PublicFail ? e.detail.replaceAll('\n', ' | ') : e.runtimeType.toString();
          if (e is PublicFail && (e.why == Redlib.notConnected || e.why == Redlib.keyRefused)) {
            // Your SecuRDP link is down (or refused the key): nothing more to ask until it's back.
            down = true;
            why = e.why;
            break;
          }
          inRow++;
          if (RegExp(r'\b429\b').hasMatch('$e ${e is PublicFail ? e.detail : ''}')) {
            // Too many requests: wait, and ask more slowly from now on. Fast catch-up goes back to the normal
            // pace and turns itself off, so it doesn't happen again.
            slowed++;
            if (fast || (bgPace && !fastOff)) {
              fast = false;
              fastOff = true;
              gap = ownGap;
              RedlibConfig.fastCatchUp.value = false;
              await RedlibConfig.save();
            } else {
              gap *= 2;
            }
            await Future<void>.delayed(mirrorSlow);
          }
          break; // this page is done for this pass; what it read so far is still marked below
        }
        final posts = <Post>[];
        var oldest = (0x7fffffff, '');
        for (final d in pg.rows) {
          // Read from Reddit's listing (through Redlib) just now: it's up, so it shows as Live, not Archive.
          final p = Post.fromJson({...slimPost(d), '_hobee_live': true, '_hobee_src': 'redlib'});
          if (p == null) continue;
          posts.add(p);
          if (p.created < oldest.$1) oldest = (p.created, 't3_${p.id}');
        }
        if (posts.isEmpty) break;
        await Db.savePosts(source, posts);
        added += posts.length;
        version.value++;
        top0 ??= posts.map((p) => p.created).reduce((a, b) => a > b ? a : b);
        bottom = oldest.$1;
        bottomId = oldest.$2;
        if (oldest.$1 <= floor) break; // reached the archive's posts: no gap left
        if (mark != null && bottom <= mark.top) {
          // Joined what an earlier pass read: carry on below it, if that didn't reach the archive either.
          bottom = mark.bottom;
          bottomId = mark.bottomId;
          if (mark.bottom <= floor) break;
          after = mark.bottomId;
          mark = null;
          continue;
        }
        after = pg.after;
        if (after == null) {
          bottom = 0; // the page has nothing older
          break;
        }
      }
      if (top0 != null && bottom != null && bottomId != null) await _setMirrorMark(source, f, top0, bottom, bottomId);
      // A rotation page that was asked (even if it failed) is done; one cut off by a stop or a closed tunnel is
      // asked first next time.
      if (!stopped && !down) _passDone.add(f.key);
      if (rest && !stopped && !down) nextKey = others[(others.indexOf(f) + 1) % others.length].key;
    }
    if (!bg) {
      AppActive.on.removeListener(onLeave);
      await _markAppPass(source, false);
      if (stopped && left.isCompleted) {
        leftMidPass = true;
        yielded = 'left_app';
      }
    }
    if (stopped) {
      // Cut short (Hobees opened, the background run's time ran out, a new refresh): not a whole pass, so the
      // next one doesn't wait [mirrorEvery] for it. The pages it read stay marked, so that one carries on.
      final b = int.tryParse(before ?? '');
      await Db.setCursor('mirror_at|$source', before);
      if (b == null) {
        _mirrorAt.remove(source);
      } else {
        _mirrorAt[source] = DateTime.fromMillisecondsSinceEpoch(b);
      }
    }
    if (!stopped) {
      _unfinished.remove(source);
      await Db.setCursor('mirror_unfinished|$source', '0');
      // Again: an app pass that this one took over from puts the older time back as it ends.
      await Db.setCursor('mirror_at|$source', '${started.millisecondsSinceEpoch}');
    }
    if (nextKey != null) await Db.setCursor('mirror_next|$source', nextKey);
    // Caught up: every favourite needed just its newest listing page, with no rate limit. The next pass then goes
    // at the normal pace.
    if (!stopped && !down) await Db.setCursor('mirror_caught|$source', !deep && slowed == 0 && inRow < mirrorGiveUp ? '1' : '0');
    // Catch up once is done only when every page was asked; cut short, the next pass tries again.
    final caughtUp = once && !stopped && !down && inRow < mirrorGiveUp && i == pages.length;
    if (caughtUp) await RedlibConfig.setCatchUpOnce(false);
    PaceLog.marker('mirror', 'asked=$i;of=${pages.length};rest=$restCount;once=$once;gap_ms=${gap0.inMilliseconds};requests=$requests;posts=$added;slowed=$slowed;fast_off=$fastOff;'
            'stopped=$stopped;down=$down;gave_up=${inRow >= mirrorGiveUp}${yielded.isEmpty ? '' : ';yielded=$yielded'}${why.isEmpty ? '' : ';why=$why'}')
        .ignore();
    followingStatus.value = down
        ? '$lead · ${why == Redlib.keyRefused ? 'SecuRDP refused the key (Settings → Redlib)' : 'Secure path not connected · open SecuRDP'}'
        : inRow >= mirrorGiveUp
        ? '$lead · the Redlib mirror refused, so only archive posts for now'
        : caughtUp
        ? '$lead · caught up: checked all ${pages.length} pages through your Redlib'
        : stopped
            ? (restCount == 0
                ? '$lead · checked $i of your top ${top.length} through a Redlib mirror'
                : '$lead · checked $i of ${pages.length} pages through your Redlib')
            : restCount == 0
                ? '$lead · checked your top ${top.length} through a Redlib mirror'
                : '$lead · checked your top ${top.length} and $restCount more through your Redlib';
    if (fastOff) followingStatus.value = '${followingStatus.value} · rate-limited: Fast catch-up turned off, back to 10 s';
    return added;
  }

  /// Next batch for [source]; returns new post count, -1 when every entry is exhausted.
  static Future<int> fetchMore(String source, {bool fromStart = false, DateTime? now}) =>
      _locked(() => _fetchMore(source, fromStart: fromStart, now: now));

  static Future<int> _fetchMore(String source, {bool fromStart = false, DateTime? now}) async {
    final pid = followingProfile(source);
    if (pid == null) return -1;
    final follows = await FollowStore.follows(pid);
    if (follows.isEmpty) {
      followingStatus.value = 'This profile has no subreddits or users yet';
      await Db.setCursor(source, null);
      return -1;
    }
    final t = (now ?? DateTime.now()).millisecondsSinceEpoch;
    _sets[pid] = (
      {for (final f in follows) if (f.kind == FollowKind.sub) f.name.toLowerCase()},
      {for (final f in follows) if (f.kind == FollowKind.user) f.name.toLowerCase()},
    );
    final states = {for (final f in follows) f: await _state(source, f)};

    // Start a refresh round when the feed opens, on pull-to-refresh, or on the first call this session. Each entry
    // is due after its learned rest ([dueAt]; quiet ones overnight); pull-to-refresh checks all but the ones just checked.
    if (fromStart || !_round.containsKey(source)) {
      final force = _force.remove(source);
      force ? _forcedRound.add(source) : _forcedRound.remove(source);
      await _planRests(follows, {for (final f in follows) f.key: states[f]!}, t);
      final stale = follows
          .where((f) => force
              ? t - states[f]!.at >= freshFor.inMilliseconds
              : t >= dueAt(states[f]!, t, key: f.key))
          .toList()
        ..sort((a, b) => roundOrder(a, b, states[a]!.at, states[b]!.at));
      _round[source] = stale;
      _logged.remove(source);
      PaceLog.marker('round_start', 'due=${stale.length};total=${follows.length};forced=$force;favs=${_favs.length};rest_min=${_otherRest.inMinutes}').ignore();
      _checked[source] = (follows.length - stale.length, follows.length, 0);
      _retried[source] = {};
      _lastTry[source] = {};
      _filled[source] = {};
      _waiting[source] = 0;
      _downInRow = 0;
      archiveDown.value = null; // ask again: it may be back
    }
    final queue = _round[source]!;
    // Entries removed from the list since the round started (or cleaned up as duplicates) are skipped; new ones
    // join the next round.
    queue.removeWhere((f) => !states.containsKey(f));
    var (checked, total, failed) = _checked[source]!;
    total = follows.length;
    var added = 0;
    var used = 0;

    Future<int> save(Follow f, List<Map<String, dynamic>> rows) async {
      final posts = <Post>[];
      for (final d in rows) {
        final p = Post.fromJson(slimPost(d));
        if (p != null) posts.add(p);
      }
      final media = posts.fold<int>(0, (a, p) => a + p.media.length);
      await Db.savePosts(source, posts);
      added += posts.length;
      if (posts.isNotEmpty) version.value++;
      return media;
    }

    final filled = _filled.putIfAbsent(source, () => {});
    // Entries whose posts don't reach back to their window yet, newest gap first.
    List<Follow> toFill() => follows.where((f) {
          final s = states[f]!;
          return !s.done && s.oldest != null && s.oldest! > horizon(f, t) && s.n < fillPosts && (filled[f.key] ?? 0) < fillPages;
        }).toList()
          ..sort((a, b) => states[b]!.oldest!.compareTo(states[a]!.oldest!));

    void status([List<Follow>? fill]) {
      _checked[source] = (checked, total, failed);
      final fl = failed > 0 ? ' · $failed failed' : '';
      final down = archiveDown.value;
      if (archiveOff) {
        followingStatus.value = 'Arctic Shift is off (Settings) · newest posts through your Redlib';
      } else if (down != null) {
        final n = _waiting[source] ?? 0;
        followingStatus.value = 'Arctic Shift is down (HTTP $down) · $n page${n == 1 ? '' : 's'} wait for it, checked first on the '
            'next refresh';
      } else if (queue.isNotEmpty) {
        FollowingRefresher.progress.value = checked / total;
        final mins = (queue.length * (gap.inMilliseconds + 1500) / 60000).ceil();
        final again = queue.where((f) => _retried[source]?.contains(f.key) ?? false).length;
        followingStatus.value = 'Checking for newer posts: $checked of $total$fl${again > 0 ? ' · $again to retry' : ''} · ~$mins min left';
      } else if (fill != null && fill.isNotEmpty) {
        FollowingRefresher.progress.value = 1 - fill.length / total;
        final pages = fillPagesLeft([for (final f in fill) (n: states[f]!.n, pages: filled[f.key] ?? 0)]);
        final mins = (pages * (gap.inMilliseconds + 1500) / 60000).ceil();
        followingStatus.value = 'All $total checked$fl · adding older posts: ${fill.length} to go · up to ~$mins min';
      } else {
        followingStatus.value = 'All $total checked$fl · scroll for older posts';
      }
    }

    // 1) refresh: newest posts first (one at a time, or two side by side when that setting is on)
    Future<void> refreshOne(Follow f) async {
      final s = states[f]!;
      checking.value = f.key;
      try {
        final rows = await _paced(f, after: s.newest, limit: s.newest == null ? pageSize : refreshSize);
        final media = await save(f, rows);
        lastCheck.value = (key: f.key, posts: rows.length, media: media, error: null);
        s.n += rows.length;
        final ts = [for (final r in rows) _ts(r)].where((x) => x > 0).toList();
        if (ts.isNotEmpty) {
          final hi = ts.reduce((a, b) => a > b ? a : b), lo = ts.reduce((a, b) => a < b ? a : b);
          if (s.newest == null || hi > s.newest!) s.newest = hi;
          if (s.oldest == null) {
            s.oldest = lo;
            s.done = rows.length < pageSize;
          }
        } else if (s.newest == null) {
          s.done = true; // nothing at all for this entry
        }
        s.quiet = rows.isEmpty ? s.quiet + 1 : 0;
        _downInRow = 0;
        archiveDown.value = null;
        s.fails = 0;
        s.err = null;
        s.at = t;
        await _save(source, f, s);
        checked++;
        checksDone++;
      } catch (e) {
        final serverDown = _serverDown(e);
        if (serverDown) {
          // The archive's fault, not this page's: it isn't marked failing, and stays due.
          if (++_downInRow >= outageAfter) archiveDown.value = RegExp(r'HTTP (5\d\d)').firstMatch('$e')?.group(1) ?? '5xx';
        } else {
          s.fails++;
        }
        s.err = failReason(e);
        lastCheck.value = (key: f.key, posts: 0, media: 0, error: s.err);
        try {
          if (!serverDown) await _save(source, f, s);
        } catch (_) {}
        if (archiveDown.value != null) {
          // Down: no more asking this round. This page waits with the rest.
          _waiting[source] = (_waiting[source] ?? 0) + 1;
          if (checking.value == f.key) checking.value = null;
          status();
          return;
        }
        // First failure: try this entry again at the end of the round (after a pause if the archive said
        // to slow down). Second failure while the archive is busy (slow-down, time-out): one last try after
        // [retryPause], so a short busy spell doesn't leave it failed until the next round. Then count it and
        // move on; the next round retries it.
        if (_retried.putIfAbsent(source, () => {}).add(f.key)) {
          queue.add(f); // the gap already grew if the archive said to slow down
        } else if (_busy(e) && _lastTry.putIfAbsent(source, () => {}).add(f.key)) {
          if (checking.value == f.key) checking.value = null;
          await Future.delayed(retryPause);
          return refreshOne(f);
        } else {
          // One page failing while the archive answers the others: counted, as any failure.
          failed++;
          checked++;
        }
      }
      if (checking.value == f.key) checking.value = null;
      status();
    }

    while (queue.isNotEmpty && used < budget && !noArchive) {
      final batch = <Follow>[];
      final n = inFlight;
      while (batch.length < n && queue.isNotEmpty && used < budget) {
        batch.add(queue.removeAt(0));
        used++;
      }
      await Future.wait(batch.map(refreshOne));
    }

    if (noArchive && queue.isNotEmpty) {
      // The archive is down or off: the pages not asked yet wait (still due, so the next round asks them first).
      _waiting[source] = (_waiting[source] ?? 0) + queue.length;
      queue.clear();
    }

    // 2) fill-back to the window, then 3) page back on scroll: entries with the newest unexplored history
    // first, so the feed stays roughly in date order. Not while the archive is down.
    var fill = queue.isEmpty && !noArchive ? toFill() : <Follow>[];
    if (queue.isEmpty && used < budget && !noArchive) {
      final open = fill.isNotEmpty
          ? fill
          : (follows.where((f) => !states[f]!.done && states[f]!.oldest != null).toList()
            ..sort((a, b) => states[b]!.oldest!.compareTo(states[a]!.oldest!)));
      final filling = fill.isNotEmpty;
      for (final f in open.take(budget - used)) {
        final s = states[f]!;
        if (filling) filled[f.key] = (filled[f.key] ?? 0) + 1; // a failed page counts too, so errors can't loop
        try {
          final rows = await _paced(f, before: s.oldest, limit: pageSize);
          await save(f, rows);
          s.n += rows.length;
          final ts = [for (final r in rows) _ts(r)].where((x) => x > 0).toList();
          if (ts.isNotEmpty) s.oldest = ts.reduce((a, b) => a < b ? a : b);
          s.done = rows.length < pageSize || ts.isEmpty;
          await _save(source, f, s);
        } catch (_) {
          // try again on a later call (the gap already grew if it was a slow-down)
        }
      }
    }

    if (queue.isEmpty && !noArchive) fill = toFill();
    if (queue.isEmpty && _logged.add(source)) {
      // A round that found nothing new may just mean the archive is behind; measure it for the feed's notice, and
      // if it is, have the refresher ask a Redlib mirror for the top pages' newest posts.
      if (!archiveOff) await ArchiveLag.check();
      await _loadMirrorAt(source);
      if (mirrorWanted(source, now: DateTime.fromMillisecondsSinceEpoch(t), force: _forcedRound.remove(source))) _mirrorDue.add(source);
      PaceLog.marker('round_end', 'checked=$checked;total=$total;failed=$failed;gap_ms=${gap.inMilliseconds}'
              '${noArchive ? ';archive_${archiveOff ? 'off' : 'down=${archiveDown.value}'};waiting=${_waiting[source]}' : ''}')
          .ignore();
    }
    _filling[source] = fill.isNotEmpty;
    status(fill);
    final allDone = queue.isEmpty && follows.every((f) => states[f]!.done);
    await Db.setCursor(source, allDone ? null : 'more');
    return allDone && added == 0 ? -1 : added;
  }

  /// Most fill-back pages still to load this round: each entry stops at [fillPages] pages or [fillPosts]
  /// posts (most reach their window sooner, so this is an upper bound).
  @visibleForTesting
  static int fillPagesLeft(Iterable<({int n, int pages})> entries) {
    var left = 0;
    for (final e in entries) {
      final byPosts = ((fillPosts - e.n) / pageSize).ceil();
      final byPages = fillPages - e.pages;
      left += (byPosts < byPages ? byPosts : byPages).clamp(1, fillPages);
    }
    return left;
  }

  /// True while a refresh round still has entries to check or fill back (it keeps going on its own until done).
  static bool refreshing(String source) => (_round[source]?.isNotEmpty ?? false) || (_filling[source] ?? false);

  static int _ts(Map d) {
    final v = d['created_utc'];
    return v is num ? v.toInt() : int.tryParse('$v') ?? 0;
  }

  @visibleForTesting
  static List<Follow> debugRound(String source, List<Follow> fs) => _round[source] = [...fs];

  @visibleForTesting
  static void debugReset() {
    nightHour.value = 4;
    archiveDown.value = null;
    _downInRow = 0;
    _waiting.clear();
    _round.clear();
    _favs = {};
    _otherRest = Duration.zero;
    _mirrorAt.clear();
    _mirrorDue.clear();
    _unfinished.clear();
    _force.clear();
    _slowUntil = DateTime.fromMillisecondsSinceEpoch(0);
    _checked.clear();
    _retried.clear();
    _lastTry.clear();
    _filled.clear();
    _filling.clear();
    _last = null;
    gap = minGap;
    followingKind.value = 0;
    FollowingRefresher.stop();
    followingStatus.value = null;
  }
}

/// Runs a profile's refresh round to the end, independent of any screen: switching tabs or opening the
/// viewer doesn't stop it. One source at a time; starting another one stops the previous loop.
class FollowingRefresher {
  static String? __source;
  static int _gen = 0;

  /// The source whose round is running (null: none), for the ring in the Following page's top bar.
  static final active = ValueNotifier<String?>(null);
  static String? get _source => __source;
  static set _source(String? s) {
    __source = s;
    active.value = s;
  }

  static bool running(String source) => _source == source;

  /// How far the running round is (0 to 1), for the ring in the Following page's top bar.
  static final progress = ValueNotifier<double>(0);

  static int _list = 0; // [FollowStore.version] the running round was planned with

  static void start(String source, {bool fromStart = false}) {
    // Opening the list again (back from a subreddit's or user's page) joins the update that is still running:
    // starting over lost its place, and asked for the pages it had just read again. A pull-down does start over,
    // and so does a list whose entries changed.
    if (_source == source && (!fromStart || (!Following.forced(source) && _list == FollowStore.version.value))) return;
    final gen = ++_gen;
    _list = FollowStore.version.value;
    progress.value = 0;
    _source = source;
    () async {
      var first = true, inBackground = false;
      final read0 = Following.checksDone + Following.mirrorPagesRead;
      try {
        while (gen == _gen) {
          final n = await Following.fetchMore(source, fromStart: first && fromStart);
          first = false;
          if (gen == _gen && Following.takeMirrorTurn(source)) {
            // A new refresh (or leaving the list) cuts a long pass short; the next one carries on.
            await Following.mirrorTop(source, keepGoing: () async => gen == _gen);
            while (Following.leftMidPass && gen == _gen) {
              // Hobees left the screen: go on when it's back, unless a background run finished the job.
              await AppActive.wait();
              if (gen != _gen) break;
              if (!await Following.mirrorStillWanted(source)) {
                Following.version.value++; // show what it saved
                // The line still said where the app's own pass stopped ("checked 33 of 70 pages").
                followingStatus.value = '${Following.mirrorLead} · finished in the background';
                inBackground = true;
                break;
              }
              if (gen == _gen) await Following.mirrorTop(source, keepGoing: () async => gen == _gen, resume: true);
            }
          }
          if (n < 0 || !Following.refreshing(source)) break;
        }
        if (gen == _gen && !inBackground) { // the background run recorded its own success, at its own time
          // A success only when something was read (an archive check or a Redlib page): a round with nothing due
          // and no Redlib pass leaves the last real success as it was.
          final line = followingStatus.value;
          if (roundFailed(line)) {
            await PageCheck.failure(source, line!);
          } else if (Following.checksDone + Following.mirrorPagesRead > read0) {
            await PageCheck.success(source);
          }
        }
      } catch (e) {
        // A failed batch ends this loop; the next refresh or scroll starts it again. Say so, rather than leave the
        // last "Checking for newer posts: X of Y" up as if it were still going.
        if (gen == _gen) {
          followingStatus.value = 'Update stopped (${Following.failReason(e)}) · pull down to retry';
          try {
            await PageCheck.failure(source, Following.failReason(e));
          } catch (_) {}
        }
      } finally {
        if (gen == _gen) _source = null;
      }
    }();
  }

  static void stop() {
    _gen++;
    _source = null;
  }
}

/// Whether a Following round's last line says it failed (not just slowed down or skipped the archive by choice).
bool roundFailed(String? line) =>
    line != null &&
    (line.startsWith('Update stopped') ||
        line.contains('Secure path not connected') ||
        line.contains('SecuRDP refused the key') ||
        line.contains('Arctic Shift is down'));

/// How a followed subreddit or user is doing, from its saved check state.
enum ChannelHealth { unchecked, active, quiet, dead, failing }

/// Failing: its last 2+ checks failed. Dead: checked, and nothing ever found or its newest post is over
/// [deadAfter] old. Quiet: newest post over a week old. Active otherwise. Unchecked: never checked yet.
ChannelHealth healthOf(FollowState s, int nowMs, {Duration deadAfter = const Duration(days: 180)}) {
  if (s.failsNow >= 2) return ChannelHealth.failing;
  if (s.lastChecked == 0) return ChannelHealth.unchecked;
  final n = s.lastPost;
  if (n == null) return s.done ? ChannelHealth.dead : ChannelHealth.unchecked;
  final age = Duration(milliseconds: nowMs - n * 1000);
  if (age > deadAfter) return ChannelHealth.dead;
  if (age > const Duration(days: 7)) return ChannelHealth.quiet;
  return ChannelHealth.active;
}

String _iso(int? ms) => ms == null ? '' : DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true).toIso8601String();

/// One CSV row per entry: name, kind, status, last post, last checked, next check, posts saved, failures, last error.
String channelReportCsv(List<Follow> follows, Map<String, FollowState> states, int nowMs) {
  String q(String x) => x.contains(RegExp('[",\n]')) ? '"${x.replaceAll('"', '""').replaceAll('\n', ' ')}"' : x;
  final rows = <String>['name,kind,status,last_post_utc,last_checked_utc,next_check_utc,posts_saved,failures_in_a_row,last_error'];
  for (final f in follows) {
    final s = states[f.key] ?? FollowState();
    rows.add([
      q(f.label), f.kind == FollowKind.sub ? 'subreddit' : 'user', healthOf(s, nowMs).name,
      _iso(s.lastPost == null ? null : s.lastPost! * 1000), _iso(s.lastChecked == 0 ? null : s.lastChecked),
      _iso(Following.nextCheck(s, nowMs, key: f.key)?.millisecondsSinceEpoch), s.n, s.failsNow, q(s.failsNow == 0 && s.fails > 0 ? '' : s.err ?? ''),
    ].join(','));
  }
  return rows.join('\n');
}
