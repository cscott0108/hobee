import 'load_status_bar.dart';
import 'dedupe.dart';
import 'masonry.dart';
import 'package:flutter/foundation.dart' show compute, setEquals, visibleForTesting;
import 'relevance.dart';
import 'viewed.dart';
import 'dart:async';
import 'dart:convert';
import 'archive.dart';
import 'following.dart';
import 'clean.dart';
import 'find.dart';
import 'find_ui.dart';
import 'clean_image.dart';
import 'package:flutter/material.dart';
import 'glass.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'api.dart';
import 'db.dart';
import 'models.dart';
import 'source_bar.dart';
import 'nav.dart';
import 'sub_search.dart';
import 'saved.dart';
import 'removed_media.dart';

enum MediaFilter { all, images, videos, galleries, text, links, documents }

const mediaFilterLabels = {
  MediaFilter.all: 'All',
  MediaFilter.images: 'Images',
  MediaFilter.videos: 'Videos',
  MediaFilter.galleries: 'Galleries',
  MediaFilter.text: 'Text',
  MediaFilter.links: 'Links',
  MediaFilter.documents: 'Docs',
};

const mediaFilterIcons = {
  MediaFilter.all: Icons.all_inclusive,
  MediaFilter.images: Icons.image_outlined,
  MediaFilter.videos: Icons.play_circle_outline,
  MediaFilter.galleries: Icons.collections_outlined,
  MediaFilter.text: Icons.notes,
  MediaFilter.links: Icons.link,
  MediaFilter.documents: Icons.description_outlined,
};

/// Which post types show. [only]: just these (empty: everything with media). [hide]: never these. A type is in at
/// most one of the two; [MediaFilter.all] is in neither.
@immutable
class TypeFilter {
  final Set<MediaFilter> only, hide;
  const TypeFilter({this.only = const {}, this.hide = const {}});
  factory TypeFilter.just(MediaFilter f) => f == MediaFilter.all ? const TypeFilter() : TypeFilter(only: {f});

  bool get isAll => only.isEmpty && hide.isEmpty;

  /// The filter after a tap on [f]'s chip: off, then only this type, then hidden, then off again. All clears.
  TypeFilter tap(MediaFilter f) {
    if (f == MediaFilter.all) return const TypeFilter();
    if (only.contains(f)) return TypeFilter(only: {...only}..remove(f), hide: {...hide, f});
    if (hide.contains(f)) return TypeFilter(only: only, hide: {...hide}..remove(f));
    return TypeFilter(only: {...only, f}, hide: hide);
  }

  bool matches(Post p) =>
      (only.isEmpty ? kindMatches(p, MediaFilter.all) : only.any((f) => kindMatches(p, f))) && !hide.any((f) => kindMatches(p, f));

  @override
  bool operator ==(Object other) => other is TypeFilter && setEquals(only, other.only) && setEquals(hide, other.hide);
  @override
  int get hashCode => Object.hash(Object.hashAllUnordered(only), Object.hashAllUnordered(hide));
}

/// Only types whose posts have no media are asked for (they show in Card / Compact, not the grid).
bool get textish =>
    mediaFilter.value.only.isNotEmpty &&
    mediaFilter.value.only.every(const {MediaFilter.text, MediaFilter.links, MediaFilter.documents}.contains);

/// Live / Archive / Removed (Deep Search). Empty = any.
final statusFilter = ValueNotifier<Set<PostStatus>>({});

/// Per chip result counts for the current list (MediaFilter or PostStatus -> n).
final chipCounts = ValueNotifier<Map<Object, int>>({});

const sorts = ['best', 'hot', 'new', 'top', 'rising', 'controversial'];
const sortTimes = ['hour', 'day', 'week', 'month', 'year', 'all'];

final mediaFilter = ValueNotifier<TypeFilter>(const TypeFilter());
final subSort = ValueNotifier<String>('new'); // e.g. "new", "top:week"
final dateRange = ValueNotifier<DateTimeRange?>(null);
final searchQuery = ValueNotifier<String>('');
final hideRead = ValueNotifier<bool>(false);
final readIds = <String>{};

/// Collapse reposts/crossposts of the same image. Separate defaults: off for feeds, on for Deep Search.
final hideDupes = ValueNotifier<bool>(false);
final hideDupesDeep = ValueNotifier<bool>(false);
/// Deep Search: hide tiles whose image is gone everywhere instead of showing 'Image gone'.
final hideGone = ValueNotifier<bool>(false);
/// Hide posts known to be removed or deleted from Reddit (flagged by the archive, or missing from Reddit's own
/// listing). On by default; choosing the Removed chip still shows them.
final hideRemoved = ValueNotifier<bool>(true);

/// True when [p] is hidden by 'Hide removed posts' under the current chips.
bool removedHidden(Post p) =>
    hideRemoved.value && !statusFilter.value.contains(PostStatus.removed) && statusOf(p) == PostStatus.removed;
/// Hide posts, subs and profiles marked 18+. Off unless turned on in Settings.
final hideAdult = ValueNotifier<bool>(false);

/// Pure: true when a post may be shown under the current content setting.
bool adultOk(Post p, {bool? hide}) => !(hide ?? hideAdult.value) || p.raw['over_18'] != true;

/// One-time move to open defaults: values stored only because they were the old defaults are reset.
/// Returns the keys that were changed (unit tested).
const openDefaultsFlag = 'openDefaults166';
const oldDefaultsOn = ['hideDupesDeep', 'hideGone', 'hideViewed', 'hideAdult'];
Future<List<String>> migrateOpenDefaults(SharedPreferences sp) async {
  if (sp.getBool(openDefaultsFlag) == true) return const [];
  final changed = <String>[];
  for (final k in oldDefaultsOn) {
    if (sp.getBool(k) == true) {
      await sp.remove(k);
      changed.add(k);
    }
  }
  await sp.setBool(openDefaultsFlag, true);
  return changed;
}
/// User and subreddit pages and Following share Settings → Collapse duplicates; the logged-in feeds have their own.
bool get _deepDupes => isDeep(currentSource.value) || isSubSearch(currentSource.value) || isFollowing(effectiveSource());
bool get dupesOn => _deepDupes ? hideDupesDeep.value : hideDupes.value;
ValueNotifier<bool> get dupesNotifier => _deepDupes ? hideDupesDeep : hideDupes;

enum PostLayout { card, slides, compact, gallery }

final postLayout = ValueNotifier<PostLayout>(PostLayout.gallery);
SharedPreferences? _sp;

void markRead(String id) {
  if (readIds.add(id)) _sp?.setStringList('readIds', readIds.toList());
}

bool get sortable => currentSource.value == 'home' || currentSource.value.startsWith('r/') || currentSource.value.startsWith('u/');

/// Fires when anything affecting what is displayed (but not what is fetched) changes.
/// Sort by relevance while a keyword is present.
final relevanceSort = ValueNotifier<bool>(true);

/// The same choice for Following lists, where a search shows newest first unless you pick Relevance.
final followingRelevance = ValueNotifier<bool>(false);

/// Relevance order is on for the feed being shown.
bool get relevanceOn => isFollowing(effectiveSource()) ? followingRelevance.value : relevanceSort.value;
set relevanceOn(bool v) {
  if (isFollowing(effectiveSource())) {
    followingRelevance.value = v;
  } else {
    relevanceSort.value = v;
  }
}

/// Relevance ranking for the current source and query. Small sets rank inline; big ones in an isolate.
class Rel {
  static final ready = ValueNotifier<int>(0);
  static String _key = '';
  static Map<String, RHit>? _hits;
  static bool active = false;

  static RQuery sourceQuery() {
    final s = currentSource.value;
    return isSubSearch(s) ? parseQuery(subParts(s).q) : RQuery.empty;
  }

  static String queryText() {
    final s = currentSource.value;
    return [if (isSubSearch(s)) subParts(s).q, searchQuery.value].where((x) => x.trim().isNotEmpty).join(' ');
  }

  static RHit? hitOf(String id) => active ? (_hits == null ? null : _hits![id]) : null;

  static RDoc docOf(Post p) {
    String s(Object? o) => o is String ? o : '';
    final url = s(p.raw['url_overridden_by_dest'] ?? p.raw['url']);
    return RDoc([
      p.title,
      '${s(p.raw['link_flair_text'])} ${s(p.raw['author_flair_text'])}',
      s(p.raw['selftext']),
      url.contains('/comments/') ? '' : '${s(p.raw['domain'])} ${Uri.tryParse(url)?.path ?? ''}',
      p.subreddit,
    ], p.author, p.created, (p.raw['score'] as num?)?.toInt() ?? 0);
  }

  /// Feeds up to this size rank inline; bigger ones rank in an isolate (and match without typos meanwhile).
  static const inlineMax = 1500;

  /// Test seam: runs one ranking job (an isolate in the app).
  static Future<Map<int, RHit>> Function((List<RDoc>, String) job) runJob = (j) => compute(rankJob, j);
  @visibleForTesting
  static int jobsStarted = 0;

  static String _hitsQ = '', _hitsSrc = ''; // what the current ranking was made for
  static int _gen = 0; // bumps when an inline ranking replaces the results
  static bool _running = false;
  static (List<Post>, String, String, String)? _next; // newest list waiting: posts, key, query, source

  // A reload of the same posts gives a new list object, so the key is the posts themselves, not the list.
  static String _keyOf(String qs, List<Post> all) =>
      '${currentSource.value}|$qs|${all.length}|${all.isEmpty ? '' : '${all.first.id}|${all.last.id}'}';

  static Map<String, RHit> _byId(List<Post> all, Map<int, RHit> r) => {for (final e in r.entries) all[e.key].id: e.value};

  static Map<String, RHit>? hitsFor(List<Post> all) {
    final qs = queryText();
    if (qs.isEmpty || parseQuery(qs).isEmpty) { active = false; _next = null; return null; }
    final key = _keyOf(qs, all);
    if (key == _key) { active = true; return _hits; }
    final src = currentSource.value;
    if (all.length <= inlineMax) {
      _gen++;
      _next = null;
      _key = key;
      _hitsQ = qs;
      _hitsSrc = src;
      _hits = _byId(all, rankDocs([for (final p in all) docOf(p)], parseQuery(qs)));
      active = true;
      return _hits;
    }
    // Only one ranking runs at a time; while it runs, only the newest list waits (older ones are dropped).
    if (_next?.$2 != key) _next = (all, key, qs, src);
    _pump();
    // Same search on the same feed, posts added: keep the last ranking until the new one is ready.
    if (_hits != null && _hitsQ == qs && _hitsSrc == src) { active = true; return _hits; }
    active = false;
    return null; // plain matching until the ranked list is ready
  }

  static void _pump() {
    final n = _next;
    if (_running || n == null) return;
    _next = null;
    final (all, key, qs, src) = n;
    if (queryText() != qs || currentSource.value != src) return _pump(); // the search moved on
    _running = true;
    jobsStarted++;
    final gen = _gen;
    runJob(([for (final p in all) docOf(p)], qs)).then((r) {
      if (gen == _gen && queryText() == qs && currentSource.value == src) {
        _key = key;
        _hitsQ = qs;
        _hitsSrc = src;
        _hits = _byId(all, r);
        ready.value++;
      }
    }, onError: (_) {}).whenComplete(() {
      _running = false;
      _pump();
    });
  }

  @visibleForTesting
  static void debugReset() {
    _key = _hitsQ = _hitsSrc = '';
    _hits = null;
    _next = null;
    _running = false;
    jobsStarted = 0;
    active = false;
    runJob = (j) => compute(rankJob, j);
  }
}

final viewFilters = Listenable.merge([relevanceSort, followingRelevance, Rel.ready, mediaFilter, statusFilter, dateRange, searchQuery, hideRead, hideDupes, hideDupesDeep, hideGone, hideRemoved, hideAdult, srSort, RemovedMedia.version]);

// ---- filters remembered per screen (home feeds vs Deep Search) ----
String _scope = 'main';
DateTimeRange? _pendingDeep;

/// Pre-set the Deep Search date filter (used by time-window suggestions).
void presetDeepRange(DateTimeRange r) => _pendingDeep = r; // applied when the page opens

/// The date filter belongs to the page it was set on: opening another page starts without one, and coming
/// back (Back, the back-to-picture chain) puts it back.
final _rangeBy = <String, DateTimeRange>{};

/// Which date filter a page opens with (and remembers a change on the page you're on).
@visibleForTesting
DateTimeRange? rangeForPage(String src) => _rangeBy[src];
@visibleForTesting
void rememberRange(String src, DateTimeRange? r) => r == null ? _rangeBy.remove(src) : _rangeBy[src] = r;
String _scopeOf(String src) => src.startsWith('deep:') ? 'deep' : 'main';

void _saveScope(SharedPreferences sp, String scope) {
  final r = dateRange.value;
  sp.setString('filters.$scope', jsonEncode({
    'only': [for (final f in mediaFilter.value.only) f.index],
    'hide': [for (final f in mediaFilter.value.hide) f.index],
    'q': searchQuery.value,
    'st': [for (final x in statusFilter.value) x.index],
    if (r != null) 'd': [r.start.millisecondsSinceEpoch, r.end.millisecondsSinceEpoch],
  }));
}

void _loadScope(SharedPreferences sp, String scope, {bool dates = false}) {
  // Saved filters are untrusted: any bad value resets that scope instead of crashing (the app must always open).
  var m = const TypeFilter();
  String q = '';
  Set<PostStatus> st = {};
  DateTimeRange? r;
  try {
    final raw = jsonDecode(sp.getString('filters.$scope') ?? '{}');
    final j = raw is Map ? raw : const {};
    if (j['only'] is List || j['hide'] is List) {
      Set<MediaFilter> types(Object? l) =>
          {for (final i in (l is List ? l : const [])) if (i is int && i > 0 && i < MediaFilter.values.length) MediaFilter.values[i]};
      final only = types(j['only']);
      m = TypeFilter(only: only, hide: types(j['hide']).difference(only));
    } else {
      // Saved before types could be combined or hidden: one type.
      final mi = j['m'] is int ? j['m'] as int : (scope == 'main' ? sp.getInt('mediaFilter') ?? 0 : 0);
      m = TypeFilter.just(MediaFilter.values[mi.clamp(0, MediaFilter.values.length - 1)]);
    }
    q = j['q'] is String ? j['q'] as String : '';
    st = {for (final i in (j['st'] is List ? j['st'] as List : const [])) if (i is int) PostStatus.values[i.clamp(0, PostStatus.values.length - 1)]};
    final d = j['d'];
    if (d is List && d.length == 2 && d[0] is int && d[1] is int && (d[0] as int) <= (d[1] as int)) {
      r = DateTimeRange(start: DateTime.fromMillisecondsSinceEpoch(d[0] as int), end: DateTime.fromMillisecondsSinceEpoch(d[1] as int));
    }
  } catch (_) {
    sp.remove('filters.$scope');
  }
  mediaFilter.value = m;
  searchQuery.value = q;
  statusFilter.value = st;
  // Dates only at app start, for the page you were on; after that they go with each page (see [rangeForPage]).
  if (dates) dateRange.value = r;
}

/// Safe mode: wipe every saved search/filter state so nothing restored can break the app.
Future<void> resetSearchState() async {
  final sp = _sp ?? await SharedPreferences.getInstance();
  for (final k in sp.getKeys().toList()) {
    if (k.startsWith('filters.') || k == 'mediaFilter' || k == 'subSort') await sp.remove(k);
  }
  restoringFilters = false;
  relevanceSort.value = false;
  mediaFilter.value = const TypeFilter();
  searchQuery.value = '';
  statusFilter.value = {};
  dateRange.value = null;
}

bool get anyFilter => !mediaFilter.value.isAll || searchQuery.value.isNotEmpty || statusFilter.value.isNotEmpty || dateRange.value != null;

/// True while filters are being put back after a profile; listeners must not refetch.
bool restoringFilters = false;

void clearFilters() {
  mediaFilter.value = const TypeFilter();
  searchQuery.value = '';
  statusFilter.value = {};
  dateRange.value = null;
}

Future<void> loadFilterPrefs() async {
  final sp = await SharedPreferences.getInstance();
  _sp = sp;
  await migrateOpenDefaults(sp);
  subSort.value = sp.getString('subSort') ?? 'new';
  hideRead.value = sp.getBool('hideRead') ?? false;
  originalQuality.value = sp.getBool('originalQuality') ?? true;
  cleanDownloads.value = sp.getBool('cleanDownloads') ?? true;
  cleanJpegs.value = sp.getBool('cleanJpegs') ?? true;
  cleanJpegs.addListener(() => sp.setBool('cleanJpegs', cleanJpegs.value));
  saveOriginalBytes.value = sp.getBool('saveOriginalBytes') ?? false;
  saveOriginalBytes.addListener(() => sp.setBool('saveOriginalBytes', saveOriginalBytes.value));
  cleanDownloads.addListener(() => sp.setBool('cleanDownloads', cleanDownloads.value));
  saveTo.value = sp.getString('saveTo') == 'phone' ? SaveTo.phone : SaveTo.hobees;
  saveTo.addListener(() => sp.setString('saveTo', saveTo.value.name));
  originalQuality.addListener(() => sp.setBool('originalQuality', originalQuality.value));
  prefetchAhead.value = sp.getBool('prefetchAhead') ?? false;
  prefetchAhead.addListener(() => sp.setBool('prefetchAhead', prefetchAhead.value));
  originalShapeGrid.value = sp.getBool('originalShapeGrid') ?? true;
  originalShapeGrid.addListener(() => sp.setBool('originalShapeGrid', originalShapeGrid.value));
  hideDupes.value = sp.getBool('hideDupes') ?? false;
  hideDupesDeep.value = sp.getBool('hideDupesDeep') ?? false;
  hideGone.value = sp.getBool('hideGone') ?? false;
  hideAdult.value = sp.getBool('hideAdult') ?? false;
  hideAdult.addListener(() => sp.setBool('hideAdult', hideAdult.value));
  hideGone.addListener(() => sp.setBool('hideGone', hideGone.value));
  hideRemoved.value = sp.getBool('hideRemoved') ?? true;
  hideRemoved.addListener(() => sp.setBool('hideRemoved', hideRemoved.value));
  hideDupes.addListener(() => sp.setBool('hideDupes', hideDupes.value));
  videoFrameHashing.value = sp.getBool('videoFrameHashing') ?? false;
  videoFrameHashing.addListener(() => sp.setBool('videoFrameHashing', videoFrameHashing.value));
  hideDupesDeep.addListener(() => sp.setBool('hideDupesDeep', hideDupesDeep.value));
  readIds.addAll(sp.getStringList('readIds') ?? []);
  postLayout.value = PostLayout.values[(sp.getInt('postLayout') ?? 3).clamp(0, 3)];
  hideRead.addListener(() => sp.setBool('hideRead', hideRead.value));
  postLayout.addListener(() => sp.setInt('postLayout', (_lentFrom ?? postLayout.value).index));
  _scope = _scopeOf(currentSource.value);
  _loadScope(sp, _scope, dates: true);
  if (dateRange.value != null) rememberRange(currentSource.value, dateRange.value);
  dateRange.addListener(() => rememberRange(currentSource.value, dateRange.value));
  currentSource.addListener(() {
    final src = currentSource.value;
    final s = _scopeOf(src);
    if (s != _scope) {
      _saveScope(sp, _scope);
      _scope = s;
      _loadScope(sp, s);
    }
    final want = (s == 'deep' ? _pendingDeep : null) ?? rangeForPage(src);
    if (s == 'deep') _pendingDeep = null;
    if (dateRange.value != want) dateRange.value = want;
  });
  for (final n in [mediaFilter, statusFilter, dateRange, searchQuery]) {
    n.addListener(() => _saveScope(sp, _scope));
  }
  subSort.addListener(() => sp.setString('subSort', subSort.value));
}

/// Cache/fetch key: subreddits include sort so each sort has its own listing.
String effectiveSource() {
  final s = currentSource.value;
  if (s == 'home') return 'home|${subSort.value}';
  if (s.startsWith('r/')) return '$s|${subSort.value == 'best' ? 'hot' : subSort.value}';
  if (s.startsWith('u/')) return '$s|${const {'best': 'hot', 'rising': 'hot'}[subSort.value] ?? subSort.value}';
  return s;
}

String sortLabel(String s) {
  final p = s.split(':');
  final n = p[0][0].toUpperCase() + p[0].substring(1);
  return p.length > 1 ? '$n · ${p[1]}' : n;
}

MediaFilter kindOf(Post p) {
  if (p.media.length > 1) return MediaFilter.galleries;
  if (p.media.isNotEmpty && p.media.first.type != MediaType.image) return MediaFilter.videos;
  return MediaFilter.images;
}

bool kindMatches(Post p, MediaFilter f) => switch (f) {
      MediaFilter.all => p.media.isNotEmpty,
      MediaFilter.images || MediaFilter.videos || MediaFilter.galleries => p.media.isNotEmpty && kindOf(p) == f,
      MediaFilter.text => p.media.isEmpty && !isDocument(p) && !isLink(p),
      MediaFilter.links => isLink(p),
      MediaFilter.documents => isDocument(p),
    };

String _tq = '';
List<String> _terms = const [];
List<String> get searchTerms {
  final q = Rel.queryText();
  if (_tq != q) {
    _tq = q;
    final r = parseQuery(q);
    _terms = r.highlight.isEmpty && q.isNotEmpty && r.author == null && r.sub == null ? queryTerms(q) : r.highlight;
  }
  return _terms;
}

/// Everything except the type and status chips: read, date and the search text.
bool baseMatches(Post p, {bool text = true, bool typos = true}) {
  if (hideRead.value && readIds.contains(p.id)) return false;
  final r = dateRange.value;
  if (r != null) {
    final d = p.date.toLocal();
    if (d.isBefore(r.start) || !d.isBefore(r.end.add(const Duration(days: 1)))) return false;
  }
  return !text || textMatches(p, searchTerms, typos: typos);
}

/// Pages that show Live / Archive / Removed: Deep Search profiles and subreddit pages.
bool hasStatus(String source) => isDeep(source) || isSubSearch(source);

bool _statusOk(Post p, bool deep) => !deep || statusFilter.value.isEmpty || statusFilter.value.contains(statusOf(p));

bool matches(Post p) {
  if (!mediaFilter.value.matches(p)) return false;
  if (!_statusOk(p, hasStatus(currentSource.value))) return false;
  if (removedHidden(p)) return false;
  return baseMatches(p);
}

/// Counts for every chip given the other active filters; published to [chipCounts].
void publishCounts(List<Post> all) => filterAndCount(all);

/// One pass: publishes chip counts and returns the posts that match every filter.
/// (Was two passes per change, each running the typo matcher over every post.)
List<Post> filterAndCount(List<Post> all) {
  final deep = hasStatus(currentSource.value);
  final sr = isSubSearch(currentSource.value);
  final hv = Viewed.hide.value;
  final hits = Rel.hitsFor(all);
  // A big feed matches by plain text while its ranking runs: one-typo matching over every word is too slow.
  final typos = all.length <= Rel.inlineMax;
  final mf = mediaFilter.value;
  final c = <Object, int>{};
  final out = <Post>[];
  for (final p0 in all) {
    final p = RemovedMedia.shown(p0); // a removed post with dead media counts as a text post
    if (!subOk(p)) continue;
    if (sr && hv && Viewed.has(p.author)) continue;
    if (hits != null && !hits.containsKey(p.id)) continue;
    if (!baseMatches(p, text: hits == null, typos: typos)) continue;
    if (removedHidden(p)) {
      if (deep && mf.matches(p)) c[PostStatus.removed] = (c[PostStatus.removed] ?? 0) + 1; // the chip still shows how many
      continue;
    }
    final st = _statusOk(p, deep);
    final typeOk = mf.matches(p);
    if (st && typeOk) out.add(p);
    if (st) {
      for (final f in MediaFilter.values) {
        if (kindMatches(p, f)) c[f] = (c[f] ?? 0) + 1;
      }
    }
    if (deep && typeOk) {
      final s = statusOf(p);
      c[s] = (c[s] ?? 0) + 1;
    }
  }
  if (!_sameCounts(chipCounts.value, c)) chipCounts.value = c;
  if (sr) srSortList(out);
  if (hits != null && relevanceOn) out.sort((a, b) => (hits[b.id]?.score ?? 0).compareTo(hits[a.id]?.score ?? 0));
  return out;
}

/// What the database can pre-filter for a search: one group of words per search term (any word of a group
/// may match; "a OR b" puts both in one group), each cut to its start so plurals and endings still match
/// ("kitties" looks for "kitti"); words under 3 letters, phrases' short words and excluded terms are left to
/// the app. Plus the u/ and r/ filters.
({List<List<String>> anyOf, String? author, String? sub}) dbSearch(String query) {
  final q = parseQuery(query);
  String stem(String w) => w.length <= 4 ? w : w.substring(0, (w.length - 2) < 4 ? 4 : w.length - 2);
  final groups = <int, List<String>>{};
  for (final t in q.pos) {
    final words = [for (final w in t.words) if (w.length >= 3) w];
    if (words.isEmpty) {
      groups[t.group] = const []; // a group with an unusable term can't be narrowed down
      continue;
    }
    // A phrase: its longest word is enough to narrow down.
    final w = words.reduce((a, b) => b.length > a.length ? b : a);
    final g = groups[t.group];
    if (g != null && g.isEmpty) continue;
    (groups[t.group] ??= []).add(stem(w));
  }
  return (anyOf: [for (final g in groups.values) if (g.isNotEmpty) g], author: q.author, sub: q.sub);
}

/// True when [dbSearch] of [query] can narrow a big feed down (a word of 3+ letters, or a u/ or r/ filter).
bool dbSearchUsable(String query) {
  final q = dbSearch(query);
  return q.anyOf.isNotEmpty || q.author != null || q.sub != null;
}

bool _sameCounts(Map<Object, int> a, Map<Object, int> b) => a.length == b.length && a.entries.every((e) => b[e.key] == e.value);

/// Pages older listings until the oldest cached post is older than [start], or the listing ends.
/// Returns null on success or an error string.
Future<String?> pageUntil(String src, DateTime start, void Function(int pages, DateTime? oldest) prog) async {
  var pages = 0;
  try {
    while (effectiveSource() == src) {
      final posts = await Db.load(src);
      final oldest = posts.isEmpty ? null : posts.map((p) => p.created).reduce((a, b) => a < b ? a : b);
      final od = oldest == null ? null : DateTime.fromMillisecondsSinceEpoch(oldest * 1000);
      prog(pages, od);
      if (od != null && od.isBefore(start)) return null;
      final (_, done) = await Db.cursor(src);
      if (done) return null;
      final n = await Api.fetchMore(src);
      if (n < 0) return null;
      pages++;
    }
  } catch (e) {
    return '$e';
  }
  return null;
}

String _d(DateTime d) => '${d.day}/${d.month}/${d.year % 100}';

/// Compact row: media chips + date / search / sort actions.
class FilterBar extends StatelessWidget {
  const FilterBar({super.key});

  Future<void> _pickDate(BuildContext context) async {
    final now = DateTime.now();
    final r = await showDateRangePicker(
      context: context,
      firstDate: DateTime(2005, 6),
      lastDate: DateTime(now.year, now.month, now.day),
      initialDateRange: dateRange.value,
      helpText: 'Show posts between',
    );
    if (r != null) dateRange.value = r;
  }

  /// Tapping the date chip: change the dates or clear them (the date picker itself has no Clear).
  Future<void> _dateMenu(BuildContext context) async {
    final clear = await showModalBottomSheet<bool>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          ListTile(leading: const Icon(Icons.edit_calendar), title: const Text('Change dates'), onTap: () => Navigator.pop(ctx, false)),
          ListTile(key: const Key('clear-dates'), leading: const Icon(Icons.event_busy), title: const Text('Clear dates'), onTap: () => Navigator.pop(ctx, true)),
        ]),
      ),
    );
    if (clear == true) {
      dateRange.value = null;
    } else if (clear == false && context.mounted) {
      await _pickDate(context);
    }
  }

  Future<void> _search(BuildContext context) async {
    final c = TextEditingController(text: searchQuery.value);
    final s = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Search cached posts'),
        content: TextField(
          controller: c,
          autofocus: true,
          decoration: const InputDecoration(hintText: 'Title or subreddit', prefixIcon: Icon(Icons.search)),
          onSubmitted: (v) => Navigator.pop(ctx, v),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, ''), child: const Text('Clear')),
          FilledButton(onPressed: () => Navigator.pop(ctx, c.text), child: const Text('Search')),
        ],
      ),
    );
    if (s != null) searchQuery.value = s.trim();
  }

  Future<void> _sort(BuildContext context) => showSortSheet(context);

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return ListenableBuilder(
      listenable: Listenable.merge([viewFilters, subSort, currentSource, chipCounts]),
      builder: (_, _) {
        final r = dateRange.value;
        final deep = hasStatus(currentSource.value);
        final n = chipCounts.value;
        String lbl(String t, Object k) => n.isEmpty ? t : '$t ${n[k] ?? 0}';
        return Column(children: [
          SizedBox(
            height: 48,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(8, 4, 4, 4),
              child: Row(children: [
                const Expanded(child: InstantSearchField()),
                IconButton(
                  icon: Icon(Icons.date_range, color: r != null ? cs.primary : null),
                  tooltip: r == null ? 'Filter by date' : '${_d(r.start)} to ${_d(r.end)}',
                  visualDensity: VisualDensity.compact,
                  onPressed: () => _pickDate(context),
                ),
                IconButton(
                  icon: const Icon(Icons.image_search),
                  tooltip: 'Find this photo',
                  visualDensity: VisualDensity.compact,
                  onPressed: () => findPhotoFromPicker(context),
                ),
                IconButton(
                  icon: const Icon(Icons.travel_explore),
                  tooltip: 'Search everything saved',
                  visualDensity: VisualDensity.compact,
                  onPressed: () => Navigator.push(context, fadeRoute(const CacheSearchScreen())),
                ),
                if (anyFilter)
                  IconButton(icon: const Icon(Icons.filter_alt_off_outlined), tooltip: 'Clear all', visualDensity: VisualDensity.compact, onPressed: clearFilters),
              ]),
            ),
          ),
          SizedBox(
            height: 44,
            child: ListView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
              children: [
                if (sortable)
                  Padding(
                    padding: const EdgeInsets.only(right: 6),
                    child: ActionChip(
                      avatar: Icon(Icons.sort, size: 16, color: cs.primary),
                      label: Text(sortLabel(subSort.value)),
                      visualDensity: VisualDensity.compact,
                      onPressed: () => _sort(context),
                    ),
                  ),
                if (r != null)
                  Padding(
                    padding: const EdgeInsets.only(right: 6),
                    child: InputChip(
                      avatar: Icon(Icons.date_range, size: 16, color: cs.primary),
                      label: Text('${_d(r.start)} to ${_d(r.end)}'),
                      visualDensity: VisualDensity.compact,
                      onPressed: () => _dateMenu(context),
                      onDeleted: () => dateRange.value = null,
                      deleteButtonTooltipMessage: 'Clear dates',
                    ),
                  ),
                for (final f in MediaFilter.values)
                  Padding(
                    padding: const EdgeInsets.only(right: 6),
                    child: TypeChip(f, label: lbl(mediaFilterLabels[f]!, f)),
                  ),
                if (deep) ...[
                  const SizedBox(width: 6),
                  for (final st in PostStatus.values)
                    Padding(
                      padding: const EdgeInsets.only(right: 6),
                      child: FilterChip(
                        label: Text(lbl(statusLabels[st]!, st)),
                        visualDensity: VisualDensity.compact,
                        selected: statusFilter.value.contains(st),
                        onSelected: (v) => statusFilter.value = v ? {...statusFilter.value, st} : ({...statusFilter.value}..remove(st)),
                      ),
                    ),
                ],
              ],
            ),
          ),
        ]);
      },
    );
  }
}

/// A post type's chip: tap for only this type (green, a check), again to hide it (red, crossed out), again for off.
class TypeChip extends StatelessWidget {
  final MediaFilter type;
  final String label;
  const TypeChip(this.type, {super.key, required this.label});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final dark = cs.brightness == Brightness.dark;
    final v = mediaFilter.value;
    final all = type == MediaFilter.all;
    final on = v.only.contains(type), off = v.hide.contains(type);
    final (Color? bg, Color fg) = on
        ? (dark ? const Color(0xFF1B5E20) : const Color(0xFFC8E6C9), dark ? Colors.white : const Color(0xFF0B3D0F))
        : off
            ? (cs.errorContainer, cs.onErrorContainer)
            : all && v.isAll
                ? (cs.secondaryContainer, cs.onSecondaryContainer)
                : (null, cs.onSurface);
    return ActionChip(
      key: Key('type-${type.name}'),
      avatar: Icon(on ? Icons.check : (off ? Icons.block : mediaFilterIcons[type]), size: 16, color: fg),
      label: Text(label, style: TextStyle(color: fg, decoration: off ? TextDecoration.lineThrough : null, decorationColor: fg)),
      backgroundColor: bg,
      visualDensity: VisualDensity.compact,
      tooltip: all
          ? 'Every type with media'
          : on
              ? 'Showing only this type. Tap to hide it'
              : off
                  ? 'Hidden. Tap to turn off'
                  : 'Tap to show only this type, twice to hide it',
      onPressed: () => mediaFilter.value = v.tap(type),
    );
  }
}

/// AppBar bottom combining source tabs and filter row.
class SourceAndFilterBar extends StatelessWidget implements PreferredSizeWidget {
  final bool sources;
  /// The page's loading bar, dropping down above the search row while it loads (the bar grows with it).
  final LoadStatus? status;
  const SourceAndFilterBar({super.key, this.sources = true, this.status});
  @override
  Size get preferredSize => Size.fromHeight((sources ? 140 : 92) + (status?.extent ?? 0));
  @override
  Widget build(BuildContext context) => MediaQuery.withClampedTextScaling(
        // Fixed-height bar: cap huge system font sizes so chips and the search field are never cut off.
        maxScaleFactor: 1.15,
        child: ClipRect(
          child: Column(children: [
            if (status case final st? when st.extent > 0)
              SizedBox(
                height: st.extent,
                child: ClipRect(
                    child: OverflowBox(
                        alignment: Alignment.bottomCenter,
                        minHeight: st.full,
                        maxHeight: st.full,
                        child: LoadStatusLine(st))),
              ),
            if (sources) const SizedBox(height: 48, child: SourceBar()),
            const SizedBox(height: 92, child: FilterBar()),
          ]),
        ),
      );
}

Widget _row(BuildContext ctx, IconData icon, String label, VoidCallback onTap, {Widget? trailing}) => ListTile(
      leading: Icon(icon, color: Theme.of(ctx).colorScheme.onSurface),
      title: Text(label, style: const TextStyle(fontSize: 16)),
      trailing: trailing,
      minLeadingWidth: 40,
      contentPadding: const EdgeInsets.symmetric(horizontal: 24),
      onTap: onTap,
    );

Future<T?> _sheet<T>(BuildContext context, Widget Function(BuildContext) b) => showModalBottomSheet<T>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      elevation: 0,
      builder: (ctx) => Glass(
        radius: const BorderRadius.vertical(top: Radius.circular(28)),
        child: SafeArea(child: SingleChildScrollView(child: Column(mainAxisSize: MainAxisSize.min, children: [
          Center(child: Container(width: 36, height: 4, margin: const EdgeInsets.symmetric(vertical: 10), decoration: BoxDecoration(color: Theme.of(ctx).colorScheme.onSurfaceVariant.withValues(alpha: 0.5), borderRadius: BorderRadius.circular(2)))),
          b(ctx), const SizedBox(height: 8)]))),
      ),
    );

Future<void> showSortSheet(BuildContext context) async {
  final cur = subSort.value.split(':')[0];
  const icons = {
    'best': Icons.rocket_launch_outlined,
    'hot': Icons.local_fire_department_outlined,
    'new': Icons.new_releases_outlined,
    'rising': Icons.trending_up,
    'top': Icons.bar_chart,
    'controversial': Icons.bolt_outlined,
  };
  final home = currentSource.value == 'home';
  final k = await _sheet<String>(context, (ctx) => Column(children: [
        for (final s in ['best', 'hot', 'new', 'rising', 'top', 'controversial'])
          if (s != 'best' || home)
            _row(ctx, icons[s]!, sortLabel(s), () => Navigator.pop(ctx, s),
                trailing: cur == s ? Icon(Icons.check, color: Theme.of(ctx).colorScheme.primary) : null),
      ]));
  if (k == null || !context.mounted) return;
  if (k == 'top' || k == 'controversial') {
    final curT = subSort.value.startsWith('$k:') ? subSort.value.split(':')[1] : null;
    final t = await _sheet<String>(context, (ctx) => Column(children: [
          Padding(padding: const EdgeInsets.only(bottom: 8), child: Text('${sortLabel(k)} of…', style: Theme.of(ctx).textTheme.titleMedium)),
          for (final t in sortTimes)
            _row(ctx, Icons.schedule, t == 'all' ? 'All Time' : 'Past ${t[0].toUpperCase()}${t.substring(1)}', () => Navigator.pop(ctx, t),
                trailing: curT == t ? Icon(Icons.check, color: Theme.of(ctx).colorScheme.primary) : null),
        ]));
    if (t != null) subSort.value = '$k:$t';
  } else {
    subSort.value = k;
  }
}

/// Requests the Home screen to switch tabs (0 = gallery grid, 1 = feed).
final homeTab = ValueNotifier<int>(0);

void applyLayout(PostLayout l) {
  if (_lentFrom != null) {
    _endLend();
    _sp?.setInt('postLayout', l.index); // picked by hand: it stays, also when it's the one lent already
  }
  _setLayout(l);
}

void _setLayout(PostLayout l) {
  postLayout.value = l;
  homeTab.value = l == PostLayout.gallery ? 0 : 1;
}

PostLayout? _lentFrom; // your own layout, while Card is lent for text posts
String _lentSource = '';

/// Card, only for reading text posts: your own layout is back once the Text filter (or the search that found them)
/// is off or another page opens, and it is the one that stays saved.
void lendTextLayout() {
  if (postLayout.value != PostLayout.gallery) return;
  _lentFrom = postLayout.value;
  _lentSource = currentSource.value;
  for (final n in <Listenable>[mediaFilter, searchQuery, currentSource]) {
    n.addListener(_lendChanged);
  }
  _setLayout(PostLayout.card);
}

void _endLend() {
  _lentFrom = null;
  for (final n in <Listenable>[mediaFilter, searchQuery, currentSource]) {
    n.removeListener(_lendChanged);
  }
}

// A moment later: a page can change the source while it is being built.
void _lendChanged() => scheduleMicrotask(() {
      final back = _lentFrom;
      if (back == null) return;
      if (currentSource.value == _lentSource && (textish || searchQuery.value.trim().isNotEmpty)) return;
      _endLend();
      _setLayout(back);
    });

Future<void> showLayoutSheet(BuildContext context) async {
  const items = [
    (PostLayout.card, Icons.view_agenda_outlined, 'Card'),
    (PostLayout.slides, Icons.view_carousel_outlined, 'Slides'),
    (PostLayout.compact, Icons.view_list_outlined, 'Compact'),
    (PostLayout.gallery, Icons.grid_view, 'Gallery'),
  ];
  final l = await _sheet<PostLayout>(context, (ctx) => Column(children: [
        for (final (v, i, t) in items)
          _row(ctx, i, t, () => Navigator.pop(ctx, v),
              trailing: postLayout.value == v ? Icon(Icons.check, color: Theme.of(ctx).colorScheme.primary) : null),
      ]));
  if (l != null) applyLayout(l);
}

Future<void> showFilterSheet(BuildContext context) => _sheet(context, (ctx) => ListenableBuilder(
      listenable: viewFilters,
      builder: (ctx, _) {
        final r = dateRange.value;
        return Column(children: [
          Padding(padding: const EdgeInsets.only(bottom: 12), child: Text('Filter Posts', style: Theme.of(ctx).textTheme.titleMedium)),
          for (final f in MediaFilter.values)
            _row(ctx, mediaFilterIcons[f]!, mediaFilterLabels[f]!, () => mediaFilter.value = mediaFilter.value.tap(f),
                trailing: f == MediaFilter.all
                    ? (mediaFilter.value.isAll ? Icon(Icons.check, color: Theme.of(ctx).colorScheme.primary) : null)
                    : mediaFilter.value.only.contains(f)
                        ? const Icon(Icons.check_circle, color: Colors.green, semanticLabel: 'Only these')
                        : mediaFilter.value.hide.contains(f)
                            ? Icon(Icons.block, color: Theme.of(ctx).colorScheme.error, semanticLabel: 'Hidden')
                            : null),
          const Divider(),
          _row(ctx, Icons.filter_none, 'Hide duplicates', () => dupesNotifier.value = !dupesNotifier.value,
              trailing: Switch(value: dupesOn, onChanged: (v) => dupesNotifier.value = v)),
          if (currentSource.value.startsWith('deep:') || isFollowing(effectiveSource()))
            _row(ctx, Icons.hide_image_outlined, 'Hide gone images', () => hideGone.value = !hideGone.value,
                trailing: Switch(value: hideGone.value, onChanged: (v) => hideGone.value = v)),
          _row(ctx, Icons.delete_sweep_outlined, 'Hide removed posts', () => hideRemoved.value = !hideRemoved.value,
              trailing: Switch(value: hideRemoved.value, onChanged: (v) => hideRemoved.value = v)),
          _row(ctx, Icons.date_range, r == null ? 'Date range…' : '${_d(r.start)} to ${_d(r.end)}', () async {
            Navigator.pop(ctx);
            await const FilterBar()._pickDate(context);
          }, trailing: r == null ? null : IconButton(tooltip: 'Clear dates', icon: const Icon(Icons.close), onPressed: () => dateRange.value = null)),
        ]);
      },
    ));

/// Main overflow sheet (Focus-style).
Future<void> showActionsSheet(BuildContext context, {required Future<void> Function() onRefresh, required VoidCallback onTop, required VoidCallback onRandom}) {
  return _sheet(context, (ctx) {
    void go(VoidCallback f) { Navigator.pop(ctx); f(); }
    return ValueListenableBuilder(
      valueListenable: hideRead,
      builder: (ctx, h, _) => Column(children: [
        _row(ctx, Icons.refresh, 'Refresh', () => go(onRefresh)),
        if (sortable) _row(ctx, Icons.sort, 'Change Sort Type', () => go(() => showSortSheet(context))),
        _row(ctx, Icons.web_asset, 'Change Post Layout', () => go(() => showLayoutSheet(context))),
        _row(ctx, Icons.search, 'Search', () => go(() => const FilterBar()._search(context))),
        _row(ctx, Icons.forum_outlined, 'Go to Subreddit', () => go(() => SourceBar.pickSub(context))),
        _row(ctx, Icons.face_outlined, 'Go to User', () => go(() => SourceBar.pickUser(context))),
        _row(ctx, Icons.history, 'Deep Search…', () => go(() => openDeepSearch())),
        _row(ctx, Icons.casino_outlined, 'Random', () => go(onRandom)),
        _row(ctx, h ? Icons.visibility_outlined : Icons.visibility_off_outlined, h ? 'Show Read Posts' : 'Hide Read Posts',
            () => hideRead.value = !hideRead.value,
            trailing: Switch(value: h, onChanged: (v) => hideRead.value = v)),
        _row(ctx, Icons.filter_alt_outlined, 'Filter Posts', () => go(() => showFilterSheet(context))),
        _row(ctx, Icons.arrow_upward, 'Go To Top', () => go(onTop)),
      ]),
    );
  });
}
