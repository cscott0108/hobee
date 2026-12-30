import 'app_active.dart';
import 'following.dart';
import 'page_check.dart';
import 'pace_log.dart';
import 'perf_log.dart';
import 'tile_image.dart';
import 'follows.dart';
import 'age.dart';
import 'saved_ui.dart';
import 'downloaded.dart';
import 'dart:async';
import 'dart:math';
import 'package:flutter/material.dart';
import 'list_footer.dart';
import 'package:flutter/rendering.dart' show ScrollCacheExtent, ScrollDirection;
import 'glass.dart';
import 'api.dart';
import 'archive.dart';
import 'archive_lag.dart';
import 'archive_ui.dart';
import 'db.dart';
import 'dedupe.dart';
import 'crash_log.dart';
import 'load_all.dart';
import 'masonry.dart';
import 'gallery_fill.dart';
import 'media_sizes.dart';
import 'filters.dart';
import 'sub_search.dart';
import 'sub_users.dart';
import 'viewed.dart';
import 'find_ui.dart';
import 'load_status_bar.dart';
import 'models.dart';
import 'removed_media.dart';
import 'source_bar.dart';
import 'viewer.dart';

const _months = ['January', 'February', 'March', 'April', 'May', 'June', 'July', 'August', 'September', 'October', 'November', 'December'];
const _headerH = 28.0;
const _cols = 3;

class _Section {
  final int year, month;
  String? custom;
  final List<int> idx = []; // indices into entries
  _Section(this.year, this.month);
  String get label => custom ?? '${_months[month - 1]} $year';
}

class GalleryScreen extends StatefulWidget {
  final String? title;
  final bool sources;
  final Widget? leading;
  final List<Widget> actions;
  final Widget? header;
  final VoidCallback? onTitleTap;
  /// Shows this source's loading in a bar that drops down above the search row (see [LoadStatus]).
  final String? statusSource;
  const GalleryScreen({super.key, this.title, this.sources = true, this.leading, this.actions = const [], this.header, this.onTitleTap, this.statusSource});
  @override
  State<GalleryScreen> createState() => _GalleryScreenState();
}

class _GalleryScreenState extends State<GalleryScreen> {
  LoadStatus? _status;

  void _makeStatus() {
    _status?.dispose();
    final src = widget.statusSource;
    _status = src == null ? null : LoadStatus(src);
  }

  @override
  void didUpdateWidget(covariant GalleryScreen old) {
    super.didUpdateWidget(old);
    if (old.statusSource != widget.statusSource) _makeStatus();
  }

  final sc = ScrollController();
  List<Entry> entries = [];
  List<_Section> sections = [];
  List<Post> _all = [];
  Map<String, List<Post>> copies = {};
  bool loading = false, done = false, seeking = false, bulk = false, cancel = false;
  int bulkPages = 0;
  String? error, seekMsg;

  bool _active = true;
  String? _loaded;

  /// Where you were in each feed this session (by tile, not pixels), so Back from a subreddit, a user or the
  /// viewer puts you where you left off instead of at the top.
  static final _places = <String, ({String key, double delta})>{};
  static final _placeAt = <String, int>{}; // created_utc of the saved place's post

  /// Loading that runs on its own (not from you scrolling or tapping Load more) stops at this many posts.
  static const autoLimit = 3000;
  DateTime _lastDrag = DateTime.fromMillisecondsSinceEpoch(0);
  // Also true for as long as a fling of yours is still moving (a long one can outlast the 3 seconds).
  bool get _youScrolled =>
      DateTime.now().difference(_lastDrag) < const Duration(seconds: 3) ||
      (sc.hasClients && sc.position.userScrollDirection != ScrollDirection.idle);

  /// What kind of feed (never a user or subreddit name), for the pace log.
  static String _kind(String? src) {
    if (src == null) return 'none';
    final i = src.indexOf(':');
    if (i > 0) return src.substring(0, i);
    if (src.startsWith('r/')) return 'sub';
    if (src.startsWith('u/')) return 'user';
    return src.split('|').first;
  }

  void _gridLog(String what, [String extra = '']) {
    PaceLog.marker('grid_$what',
            'feed=${_kind(_loaded)};posts=${_all.length};shown=${entries.length};cap=$_cap;you_scrolled=$_youScrolled${extra.isEmpty ? '' : ';$extra'}')
        .ignore();
    if (what == 'switch' || what == 'hold') PerfLog.soon('grid_$what');
  }

  /// What's on screen for the perf samples (no names).
  String _perfContext() => 'feed=${_kind(_loaded)};posts=${_all.length};shown=${entries.length}';
  Timer? _placeT;
  Timer? _aheadT;
  double _aheadAt = 0;
  final _ahead = <String>{}; // pictures already loaded ahead on this page

  /// Load the pictures of the next two screens in the direction you're scrolling, so their tiles show at once
  /// when they're built. Only pictures (into the capped picture cache); no tiles are built. Deep pages are skipped:
  /// their tiles first ask the archive where the picture is, which happens when the tile is built.
  void _lookAhead() {
    _aheadT = null;
    if (!mounted || !sc.hasClients || entries.isEmpty || isDeep(effectiveSource())) return;
    final pos = sc.position;
    final down = pos.userScrollDirection != ScrollDirection.forward; // forward = toward the top
    if ((sc.offset - _aheadAt).abs() < pos.viewportDimension / 3) return;
    _aheadAt = sc.offset;
    final w = context.size?.width;
    if (w == null) return;
    final keys = aheadOf(_tops(sections, entries, _square, w), sc.offset, pos.viewportDimension, down,
        built: pos.viewportDimension, ahead: pos.viewportDimension * 2);
    final byKey = {for (final e in entries) '${e.post.id}#${e.index}': e};
    var n = 0;
    for (final k in keys) {
      final e = byKey[k];
      if (e == null || e.item.type != MediaType.image) continue;
      final us = tileUrls(e.item);
      if (us.isEmpty || !_ahead.add(us.first)) continue;
      precacheImage(ResizeImage.resizeIfNeeded(360, null, NetworkImage(us.first)), context, onError: (_, _) {});
      if (++n >= 30) break;
    }
  }

  void _savePlace() {
    final src = _loaded;
    if (src == null || !mounted || !sc.hasClients || entries.isEmpty) return;
    final w = context.size?.width;
    if (w == null) return;
    final p = scrollPlace(_tops(sections, entries, _square, w), sc.offset);
    if (p == null) {
      _places.remove(src);
      _placeAt.remove(src);
    } else {
      _places[src] = p;
      final e = entries.where((x) => '${x.post.id}#${x.index}' == p.key).firstOrNull;
      if (e != null) _placeAt[src] = e.post.created;
    }
  }

  /// Scroll back to the saved tile, loading older chunks of a big feed until it's there.
  Future<void> _restorePlace(String src) async {
    final p = _places[src];
    if (p == null) return;
    final at = _placeAt[src];
    for (var i = 0; i < 30; i++) {
      if (!mounted || src != effectiveSource()) return;
      final w = context.size?.width ?? MediaQuery.sizeOf(context).width;
      final y = _tops(sections, entries, _square, w)[p.key];
      if (y != null) {
        _gridLog('restore', 'found_after=$i');
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && sc.hasClients) sc.jumpTo((y + p.delta).clamp(0.0, sc.position.maxScrollExtent));
        });
        return;
      }
      // The saved tile is gone (hidden, folded into a block, removed) once what's loaded reaches back past its
      // date; never load a big feed just to look for it.
      final passed = at != null && _all.isNotEmpty && _all.last.created <= at;
      if (passed || _all.length >= autoLimit) {
        _gridLog('restore', 'not_found_after=$i;passed_its_date=$passed');
        return;
      }
      if (_capMore) {
        _cap += resultStep; // the saved place is further down what's loaded
        _rebuild();
        continue;
      }
      if (!_dbMore) return;
      await _growDb();
    }
  }

  // Big feeds open as a window of the newest posts (Db.windowStep); scrolling near the end loads the next
  // chunk from the database before asking the network. Search and date ranges read the whole feed.
  bool _windowed = false, _dbMore = false, _dbLoading = false;
  String? _allSrc;
  bool get _needAll => Rel.queryText().trim().isNotEmpty || dateRange.value != null;

  // A big feed with a search or date range reads only the posts that can match (found by the database), not
  // the whole feed. [_matchKey] is the search those posts were read for (null: not a filtered read).
  String? _matchKey;
  int _count = 0;
  bool _newWhileSearching = false;

  // While you're scrolled down, what the background refresh saves waits instead of moving the grid under you:
  // [_keep] holds the posts shown when the hold began (posts older than [_keepOldest] still join at the bottom),
  // [_waiting] counts the new ones: only those newer than the newest shown ([_keepNewest]), which go in at the top.
  // Older posts saved meanwhile (filling back) take their date's place further down and aren't counted.
  // Back at the top (or the pill), they all go in at once.
  Set<String>? _keep;
  int _keepOldest = 0, _keepNewest = 0, _waiting = 0, _waitingNewest = 0;
  // 'Hide gone images' as it was when you scrolled away (tiles found gone meanwhile leave at the top).
  Set<String>? _goneSnap;
  bool _goneHeld = false;
  /// Off the very top ([atTop]): the pill shows and background changes wait.
  bool _away = false;
  bool _isAway() => _away;
  Follow? _searched; // the followed channel this search named, being checked for new posts
  String get _searchKey => '${Rel.queryText()}|${dateRange.value}';
  bool get _big => _count > Db.windowMin;
  // On a big list a search the database can't narrow down (1–2 letters) only filters the posts already loaded.
  bool get _shortSearch => _big && _needAll && dateRange.value == null && !dbSearchUsable(Rel.queryText());
  bool get _readAll => _needAll && !_shortSearch;
  bool get _bigSearch => _readAll && _big;
  static const matchCap = 2000;
  bool _matchMore = false;

  // Every feed (Following, subreddits, users, Deep Search, searches and date ranges) shows its posts
  // [resultStep] at a time, newest (or best) first, so duplicate grouping, picture checks and layout only cover
  // what's shown. Scrolling near the end shows the next step of what's loaded, then reads or fetches more.
  int _cap = resultStep;
  bool _capMore = false, _capBusy = false;
  String _capKey = '';
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final a = TickerMode.valuesOf(context).enabled;
    if (a) RemovedMedia.holdAuto = _isAway; // the grid on screen decides
    if (a && !_active) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        if (_loaded != effectiveSource()) { _switch(); } else { _rebuild(); }
      });
    }
    _active = a;
  }

  @override
  void initState() {
    super.initState();
    _makeStatus();
    currentSource.addListener(_switch);
    subSort.addListener(_switchSort);
    viewFilters.addListener(_rebuildSoon);
    Dedupe.version.addListener(_dedupeChanged);
    videoFrameHashing.addListener(_rebuildSoon);
    originalShapeGrid.addListener(_shapeChanged);
    MediaSizes.version.addListener(_shapeChanged);
    GalleryFill.filled.addListener(_galleryFilled);
    Following.version.addListener(_followingSaved);
    followingKind.addListener(_rebuildSoon);
    MediaCheck.gone.addListener(_goneChanged);
    pageSaved.addListener(_pageSaved);
    dateRange.addListener(_seek);
    Viewed.names.addListener(_viewedChanged);
    Viewed.hide.addListener(_viewedChanged);
    PerfLog.context = _perfContext;
    RemovedMedia.holdAuto = _isAway;
    sc.addListener(() {
      if (sc.position.pixels > sc.position.maxScrollExtent - 1200) _more();
      _awayChanged();
      _placeT?.cancel();
      _placeT = Timer(const Duration(milliseconds: 400), _savePlace);
      _aheadT ??= Timer(const Duration(milliseconds: 250), _lookAhead);
    });
    _switch();
  }

  @override
  void dispose() {
    _status?.dispose();
    if (PerfLog.context == _perfContext) PerfLog.context = () => '';
    if (RemovedMedia.holdAuto == _isAway) RemovedMedia.holdAuto = () => false;
    _retryT?.cancel();
    _placeT?.cancel();
    _aheadT?.cancel();
    currentSource.removeListener(_switch);
    subSort.removeListener(_switchSort);
    viewFilters.removeListener(_rebuildSoon);
    Dedupe.version.removeListener(_dedupeChanged);
    videoFrameHashing.removeListener(_rebuildSoon);
    originalShapeGrid.removeListener(_shapeChanged);
    MediaSizes.version.removeListener(_shapeChanged);
    GalleryFill.filled.removeListener(_galleryFilled);
    Following.version.removeListener(_followingSaved);
    followingKind.removeListener(_rebuildSoon);
    _folT?.cancel();
    _dupT?.cancel();
    _rebuildT?.cancel();
    MediaCheck.gone.removeListener(_goneChanged);
    pageSaved.removeListener(_pageSaved);
    _goneT?.cancel();
    dateRange.removeListener(_seek);
    sc.dispose();
    Viewed.names.removeListener(_viewedChanged);
    Viewed.hide.removeListener(_viewedChanged);
    super.dispose();
  }

  void _switchSort() {
    if (!_active) return;
    if (currentSource.value.startsWith('r/') || currentSource.value.startsWith('u/')) _switch();
  }

  Future<void> _seek() async {
    if (!_active || restoringFilters) return;
    final r = dateRange.value;
    if (r == null) {
      // Dates cleared: the full history may have more again.
      final src = effectiveSource();
      final (_, d) = await Db.cursor(src);
      if (mounted && src == effectiveSource() && done != d) setState(() => done = d);
      _checkEndSoon();
      return;
    }
    if (seeking) return;
    final src = effectiveSource();
    setState(() { seeking = true; seekMsg = 'Looking for older posts…'; });
    final err = await pageUntil(src, r.start, (pages, oldest) {
      if (!mounted) return;
      setState(() => seekMsg = 'Fetched $pages page${pages == 1 ? '' : 's'}'
          '${oldest == null ? '' : ' · back to ${oldest.day}/${oldest.month}/${oldest.year}'}');
    });
    if (!mounted) return;
    final (_, d) = await Db.cursor(src);
    if (!mounted) return;
    if (src == effectiveSource()) done = d;
    await _fromDb();
    if (!mounted) return;
    setState(() { seeking = false; seekMsg = null; if (err != null) error = err; });
  }

  Future<void> _switch() async {
    if (!_active) return;
    final src = effectiveSource();
    if (src != _loaded) {
      _ahead.clear();
      _aheadAt = 0;
    }
    // Same source with pages already in memory (e.g. back from a profile or the viewer): keep them, no refetch.
    if (src == _loaded && _all.isNotEmpty) {
      _rebuild();
      return;
    }
    _savePlace(); // the feed being left
    _keep = _goneSnap = null;
    _waiting = 0;
    _goneHeld = false;
    final from = _kind(_loaded);
    _loaded = src;
    // Start the new feed at the top: an offset left from a long feed could sit past this one's end and keep
    // 'load more' firing. The saved place (if any) is restored below.
    if (sc.hasClients && sc.offset > 0) sc.jumpTo(0);
    _gridLog('switch', 'from=$from');
    _bg = 0;
    _bgStart = DateTime.now();
    // Reading a big feed takes a moment: show the spinner, not the empty "Try again" footer.
    setState(() => _dbLoading = true);
    try {
      // A user or subreddit you follow: show its saved posts right away while the archive loads.
      try {
        await Following.channelOpened(src);
      } catch (_) {}
      await _fromDb();
    } finally {
      if (mounted) setState(() => _dbLoading = false);
    }
    await _restorePlace(src);
    final (_, d) = await Db.cursor(src);
    if (!mounted || src != effectiveSource()) return;
    setState(() => done = d);
    if (entries.isEmpty && !_onlyText) {
      await _more();
    } else {
      // Following read this page's newest posts a moment ago (they were copied in above): no need to ask again.
      // Pull down still checks.
      final fol = await Following.checkedRecently(src);
      if (!mounted || src != effectiveSource()) return;
      if (fol != null) {
        _status?.showNote('Up to date from Following · checked ${agoText(fol.millisecondsSinceEpoch)} · pull down to check now');
      } else {
        _refreshTop();
      }
    }
  }

  /// Reads the posts to show from the database: the whole feed, or for big ones the newest window (as big as
  /// the one already shown, so a reload keeps your place); [grow] appends the next chunk below it.
  Future<void> _fromDb({bool grow = false}) async {
    final src = effectiveSource();
    final n = await Db.count(src);
    _count = n;
    instantSearchDelayMs = _big ? 600 : 250;
    final (kind, limit) = Db.windowRead(count: n, shown: _all.length, sameWindow: src == _allSrc && _windowed, needAll: _readAll, grow: grow);
    final win = kind != WindowRead.all;
    final key = _bigSearch ? _searchKey : null;
    List<Post> all, fresh;
    switch (kind) {
      case WindowRead.all when key != null:
        // Only the posts that can match this search or date range, found by the database.
        final q = dbSearch(Rel.queryText());
        final r = dateRange.value;
        final (hits, more) = await Db.loadMatchingCapped(src,
            anyOf: q.anyOf, author: q.author, sub: q.sub,
            from: r == null ? null : r.start.millisecondsSinceEpoch ~/ 1000,
            to: r == null ? null : r.end.add(const Duration(days: 1)).millisecondsSinceEpoch ~/ 1000,
            cap: matchCap);
        // Typed on meanwhile: these results are already out of date, read for the new search instead.
        if (!mounted || key != (_bigSearch ? _searchKey : null)) {
          _rebuildSoon();
          return;
        }
        all = fresh = hits;
        _matchMore = more;
        _newWhileSearching = false;
        // A search naming a followed channel checks that channel next.
        if (key != _matchKey && isFollowing(src)) {
          _searched = null;
          Following.searchedFor(src, searchQuery.value).then((f) {
            if (mounted && f != null && src == effectiveSource()) setState(() => _searched = f);
          }).ignore();
        }
      case WindowRead.all:
        all = fresh = await Db.load(src);
      case WindowRead.next:
        fresh = await Db.loadPage(src, limit: limit, created: _all.last.created, id: _all.last.id);
        all = [..._all, ...fresh];
      case WindowRead.window:
        all = fresh = await Db.loadPage(src, limit: limit);
    }
    if (!mounted || src != effectiveSource()) return;
    final keep = _keep;
    if (keep != null) {
      final n0 = all.length;
      final all0 = all;
      all = [for (final p in all) if (keep.contains(p.id) || p.created < _keepOldest) p];
      if (n0 != all.length) _waiting = max(_waiting, heldCount(all0, keep, _keepOldest));
    }
    _matchKey = key;
    _all = all;
    _allSrc = src;
    _windowed = win;
    _dbMore = win && all.length < n;
    // Show posts right away; duplicate grouping catches up once saved hashes are read.
    _rebuild();
    if (!dupesOn || textish) return;
    await Dedupe.warm(fresh);
    if (!mounted || src != effectiveSource()) return;
    _rebuildSoon();
  }

  /// Next chunk of a windowed feed from the database (no network).
  Future<void> _growDb() async {
    if (_dbLoading) return;
    _gridLog('grow_db');
    setState(() => _dbLoading = true);
    try {
      await _fromDb(grow: true);
    } finally {
      if (mounted) setState(() => _dbLoading = false);
    }
  }

  /// This page's archive posts were saved while live Reddit is still being asked: show them now.
  void _pageSaved() {
    final v = pageSaved.value;
    if (v == null || !_active || !mounted || v.source != effectiveSource() || _dbLoading || _matchKey != null) return;
    _anchor = true;
    _fromDb();
  }

  Timer? _goneT;
  void _goneChanged() {
    if (!hideGone.value) return;
    if (_goneSnap != null) {
      _goneHeld = true; // scrolled down: these tiles leave once you're back at the top
      return;
    }
    _goneT ??= Timer(const Duration(milliseconds: 700), () { _goneT = null; _anchor = true; _rebuild(); });
  }

  /// Filter changes and dedupe hash updates come in bursts (typing, chips, hashing); refilter once per burst.
  Timer? _rebuildT;
  void _rebuildSoon() {
    _rebuildT?.cancel();
    _rebuildT = Timer(const Duration(milliseconds: 150), _rebuild);
  }

  int _bg = 0, _shown = 0, _textHits = 0;
  DateTime _bgStart = DateTime.now();
  bool _anchor = false;
  /// Grid shape the current [sections] were laid out with (to anchor across a shape change).
  bool _square = !originalShapeGrid.value;
  Timer? _folT;
  /// The Following refresher saved posts: reload from the database (at most every 1.5 s), keeping the view in place.
  final _folScreen = WhenOnScreen();
  void _followingSaved() {
    if (!mounted || !isFollowing(effectiveSource())) return;
    if (!_folScreen.run(_followingSaved)) return; // nobody sees the grid: reload it once, on return
    if (_matchKey != null) {
      // Searching a big feed: don't re-read under the results; offer to update instead.
      if (!_newWhileSearching && mounted) setState(() => _newWhileSearching = true);
      return;
    }
    // A windowed feed reloads only its window, and less often, so scrolling stays smooth while a refresh runs.
    // While a search or date range looks through the whole feed, every reload re-reads and re-ranks all of it,
    // so new posts join less often.
    _folT ??= Timer(Duration(milliseconds: _needAll ? 20000 : (_windowed ? 4000 : 1500)), () {
      _folT = null;
      if (!mounted || !isFollowing(effectiveSource())) return;
      if (!_folScreen.run(_followingSaved)) return; // left while this waited
      if (_dbLoading) return _followingSaved(); // a chunk is loading: reload after it, not over it
      if (_away) {
        _hold();
        _countWaiting();
        return;
      }
      _anchor = true;
      _fromDb();
    });
  }

  /// Duplicate grouping changed: refilter, keeping the tile you're looking at in place.
  /// New picture hashes can regroup the grid; while you scroll that waits until the grid stops, so the tiles
  /// don't shift under your finger.
  void _dedupeChanged() {
    if (_scrolling) {
      _dupT ??= Timer.periodic(const Duration(milliseconds: 400), (t) {
        if (!mounted) return t.cancel();
        if (_scrolling) return;
        t.cancel();
        _dupT = null;
        _anchor = true;
        _rebuildSoon();
      });
      return;
    }
    _anchor = true;
    _rebuildSoon();
  }

  Timer? _dupT;
  bool get _scrolling => sc.hasClients && sc.position.isScrollingNotifier.value;

  void _hold() {
    if (_keep != null || _all.isEmpty) return;
    _keep = {for (final p in _all) p.id};
    _keepOldest = _all.map((p) => p.created).reduce(min);
    _keepNewest = _all.map((p) => p.created).reduce(max);
    _gridLog('held_new');
  }

  Future<void> _countWaiting() async {
    final src = effectiveSource();
    final keep = _keep;
    if (keep == null) return;
    // Every post held back counts, also those filling a gap below the newest one shown (they go in near the top).
    final w = max(0, await Db.countSince(src, _keepOldest) - keep.length);
    // "· newest 2h" only when the newest waiting post is newer than the top one shown.
    final top = w > 0 ? await Db.newest(src) : 0;
    final nw = top > _keepNewest ? top : 0;
    if (!mounted || src != effectiveSource() || _keep == null) return;
    if (w != _waiting || nw != _waitingNewest) {
      setState(() {
        _waiting = w;
        _waitingNewest = nw;
      });
    }
  }

  /// Off the very top, or back: the pill and the holds follow. At the very top, whatever waited goes in. (It used
  /// to wait for half a screen: a little way down, new posts went in above you out of sight, with no count.)
  void _awayChanged() {
    if (!sc.hasClients) return;
    final far = sc.offset > atTop;
    if (far != _away) {
      setState(() => _away = far);
      if (far) _goneSnap = Set.of(MediaCheck.gone.value);
    }
    if (sc.offset <= atTop) _release();
  }

  /// Back at the top: what the refresh saved, the tiles found gone and the posts moved to text go in now.
  void _release() {
    final kept = _keep != null, gone = _goneHeld || _goneSnap != null;
    _keep = _goneSnap = null;
    _goneHeld = false;
    if (_waiting != 0) setState(() => _waiting = 0);
    RemovedMedia.release();
    if (kept) {
      _gridLog('release');
      _fromDb();
    } else if (gone) {
      _rebuild();
    }
  }

  void _toTop() {
    if (!sc.hasClients) return;
    // A long way down: jump (an animation through thousands of tiles would load them all).
    if (sc.offset > sc.position.viewportDimension * 4) {
      sc.jumpTo(0);
    } else {
      sc.animateTo(0, duration: const Duration(milliseconds: 300), curve: Curves.easeOut);
    }
  }

  /// A gallery shown with only its first picture now has all of them: shown in its place.
  void _galleryFilled() {
    final q = GalleryFill.filled.value;
    if (q == null || !mounted) return;
    final i = _all.indexWhere((p) => p.id == q.id);
    if (i < 0) return;
    _all = [..._all]..[i] = q;
    _anchor = true;
    _rebuildSoon();
  }

  void _shapeChanged() {
    _anchor = true;
    _rebuildSoon();
  }

  /// Tile aspect ratios per section.
  List<List<double>> _aspects(List<_Section> secs, List<Entry> es, bool square) =>
      [for (final s in secs) [for (final i in s.idx) tileAspect(es[i].item.aspect ?? MediaSizes.aspect(es[i].item), square: square)]];

  Map<String, double> _tops(List<_Section> secs, List<Entry> es, bool square, double w) => sectionTops(
      [for (final s in secs) [for (final i in s.idx) '${es[i].post.id}#${es[i].index}']],
      _aspects(secs, es, square), _cols, w, _headerH, groups: _groups(secs, es));

  /// Per section: the post id of items that belong to a multi-picture post (shown as one framed block).
  List<List<String?>> _groups(List<_Section> secs, List<Entry> es) =>
      [for (final s in secs) [for (final i in s.idx) es[i].post.media.length > 1 ? es[i].post.id : null]];

  void _viewedChanged() {
    if (!isSubSearch(effectiveSource()) && !isSubSearch(_loaded ?? '')) return;
    _anchor = true;
    _rebuildSoon();
  }

  void _rebuild() {
    _rebuildT?.cancel();
    if (!_active || !mounted) return;
    final wantKey = _bigSearch ? _searchKey : null;
    if (!_dbLoading && ((_windowed && _readAll) || (_big && _matchKey != wantKey))) {
      // Search and date ranges look through the whole feed (big ones through the database), not just the loaded
      // window; a changed or cleared search reads again.
      _dbLoading = true;
      _fromDb().whenComplete(() {
        if (mounted) setState(() => _dbLoading = false);
      });
      return;
    }
    final old = entries;
    final g = hideGone.value ? (_goneSnap ?? MediaCheck.gone.value) : const <String>{};
    var shown = filterAndCount(_all);
    if (g.isNotEmpty) shown = shown.where((p) => !g.contains(p.id)).toList();
    _shown = shown.length;
    final capKey = '${effectiveSource()}|${Rel.queryText()}|${dateRange.value}';
    if (capKey != _capKey) {
      _capKey = capKey;
      _cap = resultStep;
    }
    final (capped, more) = capResults(shown, _cap);
    shown = capped;
    _capMore = more;
    _textHits = textish ? 0 : shown.where((p) => p.media.isEmpty).length;
    var cp = <String, List<Post>>{};
    if (isFollowing(effectiveSource())) shown = Following.applyKind(shown, effectiveSource());
    if (dupesOn && !textish) (shown, cp) = Dedupe.collapse(shown);
    copies = cp;
    final e = flatten(shown);
    final secs = <_Section>[];
    final rel = Rel.active && relevanceOn;
    final ranked = rel || (isSubSearch(effectiveSource()) && srSort.value != SrSort.newest);
    if (ranked && e.isNotEmpty) {
      final d = e.first.post.date.toLocal();
      secs.add(_Section(d.year, d.month)..custom = rel ? 'Most relevant' : srSortLabels[srSort.value]);
    }
    for (var i = 0; i < e.length; i++) {
      if (ranked) { secs.last.idx.add(i); continue; }
      final d = e[i].post.date.toLocal();
      if (secs.isEmpty || secs.last.year != d.year || secs.last.month != d.month) secs.add(_Section(d.year, d.month));
      secs.last.idx.add(i);
    }
    final anchor = _anchor;
    _anchor = false;
    double? to;
    final square = !originalShapeGrid.value;
    if (anchor && sc.hasClients && sc.offset > 0 && old.isNotEmpty) {
      final w = context.size?.width ?? 360;
      to = anchoredOffset(sc.offset, _tops(sections, old, _square, w), _tops(secs, e, square, w));
    }
    if (mounted) setState(() { entries = e; sections = secs; _square = square; });
    _checkEndSoon();
    if (to != null) {
      final t = to;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && sc.hasClients) sc.jumpTo(t.clamp(0.0, sc.position.maxScrollExtent));
      });
      return;
    }
    if (mounted && sc.hasClients && sc.offset > 0 && sc.position.maxScrollExtent < sc.offset) sc.jumpTo(0);
  }

  Future<void> _refreshTop() async {
    try {
      await Api.fetchMore(effectiveSource(), fromStart: true);
      if (!mounted) return;
      if (_away) {
        // Refreshed from the menu while scrolled down: the new posts wait for the pill or the top.
        _hold();
        await _countWaiting();
        return;
      }
      await _fromDb();
    } catch (e) {
      if (mounted) setState(() => error = 'Refresh failed: ${'$e'.replaceFirst('Exception: ', '')}');
    }
  }

  /// Load the next page whenever the end of the list is close: on scroll, and also after a page lands or tiles get
  /// hidden (the list may not fill the screen, so no scroll event would ever come and 'Load more' would sit there).
  void _nearEnd() {
    if (_onlyText) return; // the grid shows none of them, however many load
    if (!mounted || !sc.hasClients || loading || _dbLoading || (done && !_dbMore && !_capMore) || bulk || error != null || _noGrow >= 5) return;
    if (sc.position.pixels > sc.position.maxScrollExtent - 1200) _more();
  }

  /// Only text, links or documents are asked for, and there are some: they show in Card / Compact, not in the grid.
  bool get _onlyText => entries.isEmpty && textish && _shown > 0;

  void _checkEndSoon() => WidgetsBinding.instance.addPostFrameCallback((_) => _nearEnd());

  int _errRetry = 0;
  Timer? _retryT;
  int _noGrow = 0; // auto-loads in a row that added nothing visible; stop after a few until the user scrolls
  int _auto = 0;
  Future<void> _more({bool auto = false, bool tapped = false}) async {
    // Under another page the grid doesn't update, so it still looks empty here and would load up to [autoLimit]
    // posts for nothing. Back on screen, [_rebuild] checks the end of the list again and goes on.
    if (!_active && !tapped) return;
    // Runaway guard: past [autoLimit] posts, more only loads while you're scrolling (or you tap Load more).
    if (!tapped && !_youScrolled && (_all.length >= autoLimit || _cap >= autoLimit)) {
      _gridLog('hold');
      return;
    }
    if (_capMore) {
      _gridLog('grow_shown', 'to=${_cap + resultStep}');
      // The next posts are already loaded: just show more of them (once per frame).
      if (_capBusy) return;
      _capBusy = true;
      _cap += resultStep;
      _rebuild();
      WidgetsBinding.instance.addPostFrameCallback((_) => _capBusy = false);
      _checkEndSoon();
      return;
    }
    if (_dbMore && _windowed) {
      // Saved posts first: the next chunk from the database.
      final before = entries.length;
      await _growDb();
      _noGrow = entries.length > before ? 0 : _noGrow + 1;
      _checkEndSoon();
      return;
    }
    if (loading || done) return;
    if (!auto) { _auto = 0; _noGrow = 0; _bg = 0; _bgStart = DateTime.now(); }
    final before = entries.length;
    final src = effectiveSource();
    setState(() { loading = true; error = null; });
    var again = false;
    try {
      // Hard cap: whatever stalls underneath, the spinner turns into an error with Retry.
      final n = await Api.fetchMore(src).timeout(const Duration(seconds: 120), onTimeout: () => throw TimeoutException('No response in 2 minutes, tap Retry'));
      if (src != effectiveSource()) {
        // Switched source mid-load; the new source's first page was skipped by the guard above.
        again = entries.isEmpty;
      } else {
        final (_, d) = await Db.cursor(src);
        // n < 0 also when a date filter's dates are all loaded (the full history may go on).
        done = d || n < 0;
        await _fromDb();
        // Keep fetching if this page had no media but more pages exist.
        again = !done && sc.hasClients && sc.position.maxScrollExtent < 600 && dateRange.value == null && _auto < 6;
        // Search on a subreddit: keep paging in the background until enough matches, for a while.
        if (!done && !again && isSubSearch(src) && Rel.queryText().trim().isNotEmpty &&
            keepSearching(shown: _shown, pages: _bg, spent: DateTime.now().difference(_bgStart))) {
          _bg++;
          again = true;
        }
      }
      _errRetry = 0;
      _noGrow = entries.length > before ? 0 : _noGrow + 1;
    } catch (e) {
      if (src == effectiveSource()) {
        // One quiet retry before showing the button: most failures are a host hiccup.
        if (_errRetry < 1) {
          _errRetry++;
          _retryT?.cancel();
          _retryT = Timer(const Duration(seconds: 3), () { _retryT = null; if (mounted && src == effectiveSource()) _more(auto: true); });
        } else {
          error = 'Couldn\'t load more: ${'$e'.replaceFirst('Exception: ', '')}';
        }
      }
    } finally {
      if (mounted) setState(() => loading = false);
    }
    if (again && mounted) { _auto++; await _more(auto: true); } else { _checkEndSoon(); }
  }

  int bulkAdded = 0;
  Future<void> _loadAll() async {
    if (bulk) return;
    final src = effectiveSource();
    setState(() { bulk = true; cancel = false; bulkPages = 0; bulkAdded = 0; error = null; });
    _retryT?.cancel();
    // A page may already be loading (scroll or auto load). Wait for it instead of spinning on it.
    for (var i = 0; i < 300 && loading && mounted && !cancel; i++) {
      await Future.delayed(const Duration(milliseconds: 200));
    }
    bool gone() => !mounted || cancel || src != effectiveSource();
    final runner = LoadAllRunner(
      stopped: gone,
      fetch: () async {
        final n = await Api.fetchMore(src);
        final (_, d) = await Db.cursor(src);
        return (added: n, done: n < 0 || d);
      },
      onRefresh: () async { if (!gone()) await _fromDb(); },
      onProgress: (p) { if (!gone()) setState(() { bulkPages = p.pages; bulkAdded = p.added; }); },
    );
    LoadAllEnd end;
    try {
      end = await runner.run();
    } catch (e, st) {
      CrashLog.record(e, st, 'loadAll');
      end = LoadAllEnd.gaveUp;
    }
    if (!mounted) return;
    if (src == effectiveSource()) {
      final (_, d) = await Db.cursor(src);
      if (!mounted) return;
      done = d;
    }
    setState(() {
      bulk = false;
      if (end == LoadAllEnd.gaveUp) error = 'Loading stopped after repeated errors. Tap Retry to carry on.';
    });
  }

  String get _oldest {
    if (_all.isEmpty) return '';
    final d = _all.map((p) => p.created).reduce((a, b) => a < b ? a : b);
    final t = DateTime.fromMillisecondsSinceEpoch(d * 1000).toLocal();
    return ' · back to ${t.day}/${t.month}/${t.year}';
  }

  double _offsetOf(int s, double w) =>
      sectionOffset(_aspects(sections, entries, _square), s, _cols, w, _headerH, groups: _groups(sections, entries));

  /// One section as a masonry sliver; Square mode gives the old fixed grid.
  Widget _masonry(_Section s, Widget Function(int entryIndex, bool grouped) tile) {
    final aspects = [for (final i in s.idx) tileAspect(entries[i].item.aspect ?? MediaSizes.aspect(entries[i].item), square: _square)];
    final groups = [for (final i in s.idx) entries[i].post.media.length > 1 ? entries[i].post.id : null];
    final pieces = sectionPieces(groups);
    if (pieces.length == 1 && !pieces.single.group) return masonrySliver(aspects, _cols, (j) => tile(s.idx[j], false));
    final cs = Theme.of(context).colorScheme;
    return SliverMainAxisGroup(slivers: [
      for (final p in pieces)
        if (!p.group)
          masonrySliver(aspects.sublist(p.start, p.end), _cols, (j) => tile(s.idx[p.start + j], false))
        else
          groupSliver(
            aspects: aspects.sublist(p.start, p.end),
            cols: _cols,
            color: cs.primary,
            header: _GroupHeader(entries[s.idx[p.start]].post, p.end - p.start,
                onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => Viewer(entries: entries, start: s.idx[p.start])))),
            tile: (k) => tile(s.idx[p.start + k], true),
          ),
    ]);
  }

  void _jump() {
    final years = <int, List<int>>{};
    for (var i = 0; i < sections.length; i++) {
      years.putIfAbsent(sections[i].year, () => []).add(i);
    }
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      backgroundColor: glassFill(context),
      builder: (ctx) => DraggableScrollableSheet(
        expand: false,
        initialChildSize: 0.6,
        builder: (_, c) => ListView(controller: c, children: [
          if (!done)
            ListTile(
              leading: const Icon(Icons.cloud_download_outlined),
              title: const Text('Fetch older posts (all pages)'),
              subtitle: const Text('Adds older months to this list'),
              onTap: () { Navigator.pop(ctx); _loadAll(); },
            ),
          for (final y in years.keys) ...[
            Padding(padding: const EdgeInsets.fromLTRB(16, 8, 16, 2), child: Text('$y', style: Theme.of(ctx).textTheme.titleMedium)),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              child: Wrap(spacing: 6, runSpacing: 6, children: [
                for (final si in years[y]!)
                  ActionChip(
                    label: Text('${_months[sections[si].month - 1].substring(0, 3)} (${sections[si].idx.length})'),
                    onPressed: () {
                      Navigator.pop(ctx);
                      final w = MediaQuery.of(context).size.width;
                      sc.jumpTo(_offsetOf(si, w).clamp(0, sc.position.maxScrollExtent));
                    },
                  ),
              ]),
            ),
          ],
          const SizedBox(height: 24),
        ]),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final deep = isDeep(effectiveSource());
    _status?.fit(context);
    return Scaffold(
      backgroundColor: Colors.transparent,
      extendBody: true,
      body: Stack(children: [
        RefreshIndicator(
        onRefresh: () {
          // Pulling down on a Following list checks every entry, not just the ones due.
          if (isFollowing(effectiveSource())) Following.forceFull(effectiveSource());
          return _refreshTop();
        },
        child: NotificationListener<ScrollNotification>(
          onNotification: (n) {
            if (n is UserScrollNotification) _lastDrag = DateTime.now();
            if (n is ScrollUpdateNotification && n.depth == 0) Dedupe.scrolled();
            return false;
          },
          child: CustomScrollView(
          controller: sc,
          // Build about one screen of tiles each way (going back a little is instant); further ahead, _lookAhead
          // only loads the pictures, in the direction you're scrolling.
          scrollCacheExtent: ScrollCacheExtent.pixels(MediaQuery.sizeOf(context).height),
          physics: const AlwaysScrollableScrollPhysics(),
          slivers: [
            // Rebuilt as the loading bar drops down, so the top bar grows with it.
            ListenableBuilder(listenable: Listenable.merge([_status]), builder: (_, _) => SliverAppBar(pinned: true, flexibleSpace: const GlassBar(), 
        leading: widget.leading,
        title: TitleButton(widget.title ?? 'Hobees', onTap: widget.onTitleTap),
        actions: [
          ...widget.actions,
          const GalleryButton(),
          IconButton(icon: const Icon(Icons.calendar_month), tooltip: 'Jump to month', onPressed: sections.isEmpty ? null : _jump),
          IconButton(
            tooltip: 'More', icon: const Icon(Icons.more_vert),
            onPressed: () => showActionsSheet(context,
                onRefresh: _refreshTop,
                onTop: _toTop,
                onRandom: () {
                  if (entries.isEmpty) return;
                  final i = Random().nextInt(entries.length);
                  Navigator.push(context, MaterialPageRoute(builder: (_) => Viewer(entries: entries, start: i)));
                }),
          ),
        ],
        bottom: SourceAndFilterBar(sources: widget.sources, status: _status),
      )),
            if (widget.statusSource != null) const SliverToBoxAdapter(child: ArchiveLagNotice()),
            if (widget.header != null) SliverToBoxAdapter(child: widget.header),
            if (deep)
              SliverToBoxAdapter(
                child: DeepStatusPanel(
                  all: _all, bulk: bulk, done: done, bulkPages: bulkPages, oldest: _oldest, error: error,
                  onRetry: () { setState(() => error = null); _refreshTop(); },
                  onFetchAll: _loadAll,
                  onCancel: () => setState(() => cancel = true),
                  bulkAdded: bulkAdded,
                  onShowText: () { mediaFilter.value = TypeFilter.just(MediaFilter.text); applyLayout(PostLayout.card); },
                ),
              ),
            if (_shortSearch || (_matchMore && _matchKey != null))
              SliverToBoxAdapter(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 6, 16, 0),
                  child: Text(
                      _shortSearch
                          ? 'Type 3 or more letters to search the whole list (showing matches among the loaded posts)'
                          : 'Showing the newest ${matchCap ~/ 1000},000 matches. Add a word to narrow it down.',
                      key: const Key('search-hint'),
                      style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant)),
                ),
              ),
            if (_searched != null && _matchKey != null)
              SliverToBoxAdapter(
                child: SearchedChannelRow(
                  source: effectiveSource(),
                  channel: _searched!,
                  onUpdate: () {
                    setState(() => _newWhileSearching = false);
                    _fromDb();
                  },
                  onRetry: () => Following.searchedFor(effectiveSource(), _searched!.label).ignore(),
                  onDone: () {
                    if (mounted) setState(() => _searched = null);
                  },
                ),
              ),
            if (_newWhileSearching && _matchKey != null && _searched == null)
              SliverToBoxAdapter(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(12, 6, 12, 0),
                  child: Row(children: [
                    Icon(Icons.fiber_new_outlined, size: 18, color: cs.primary),
                    const SizedBox(width: 8),
                    const Expanded(child: Text('New posts were saved since this search', style: TextStyle(fontSize: 13))),
                    TextButton(
                      key: const Key('search-update'),
                      onPressed: () {
                        setState(() => _newWhileSearching = false);
                        _fromDb();
                      },
                      child: const Text('Update'),
                    ),
                  ]),
                ),
              ),
            if (seeking)
              SliverToBoxAdapter(
                child: Column(children: [
                  const LinearProgressIndicator(),
                  Padding(padding: const EdgeInsets.all(8), child: Text(seekMsg ?? '', style: TextStyle(color: cs.onSurfaceVariant, fontSize: 12))),
                ]),
              ),
            for (final s in sections)
              SliverMainAxisGroup(slivers: [
                SliverPersistentHeader(pinned: true, delegate: _Header(s.label, '${s.idx.length}', cs)),
                _masonry(s, (i, grouped) {
                    final e = entries[i];
                    if (dupesOn && !textish) Dedupe.wantFrames(e.post); // no-op unless 'Compare video frames' is on
                    if (!_square) MediaSizes.want(e.post, e.item); // a picture that came without its size
                    GalleryFill.want(e.post); // a gallery that came with only its first picture
                    final dup = copies[e.post.id];
                    return GestureDetector(
                      onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => Viewer(entries: entries, start: i))),
                      onLongPress: () => showTileMenu(context, e.post, e.item, dup),
                      child: Padding(
                        padding: const EdgeInsets.all(1),
                        child: Stack(fit: StackFit.expand, children: [
                          if (deep)
                            ArchiveImage(key: ValueKey(e.item.thumb), post: e.post, item: e.item, cacheWidth: 360, deep: true)
                          else
                            // Preview, resized copy, then the original at tile size (as the viewer does). Only when every
                            // one is deleted (404/410) does 'Hide gone images' drop the tile.
                            TileImage(
                              urls: tileUrls(e.item),
                              label: e.post.title,
                              video: e.item.type == MediaType.image ? null : e.item,
                              // A video whose thumbnail is gone may still play: only pictures count as gone here.
                              // Deleted everywhere (404/410): the post moves to the text posts, like a removed one.
                              onGone: e.index == 0 && e.item.type == MediaType.image ? () => RemovedMedia.deleted(e.post) : null,
                              // A removed post whose media is refused or deleted moves to the text posts.
                              // A video first tries a frame and a check of the video itself (onDead).
                              onRefused: e.index == 0 && e.item.type == MediaType.image ? () => RemovedMedia.refused(e.post) : null,
                              onDead: e.index == 0 ? (code) => RemovedMedia.dead(e.post, code) : null,
                              // A gallery's pictures show together, not one by one.
                              together: e.post.media.length > 1 ? e.post.id : null,
                            ),
                          // Bottom left: where the post came from (mixed feeds only), then the author or archive status.
                          // In a framed block the header names the user and subreddit once for all its pictures.
                          if (deep || (e.index == 0 && !grouped))
                            Positioned(
                              left: deep ? 4 : 3,
                              bottom: deep ? 4 : 3,
                              right: 30,
                              child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
                                if (e.index == 0 && !grouped && showTileSub(effectiveSource(), e.post.subreddit)) ...[
                                  Flexible(child: TileSub(e.post.subreddit, key: const Key('tile-sub'))),
                                  const SizedBox(height: 2),
                                ],
                                if (deep) StatusBadge(e.post) else Flexible(child: TileAuthor(e.post.author)),
                              ]),
                            ),
                          if (e.item.type != MediaType.image)
                            const Positioned(right: 4, top: 4, child: _Badge(Icons.play_arrow_rounded)),
                          // Downloaded already (either gallery): a check under the play badge.
                          ValueListenableBuilder(
                            valueListenable: Downloaded.urls,
                            builder: (_, d, _) => d.contains(e.item.url)
                                ? Positioned(right: 4, top: e.item.type != MediaType.image ? 28 : 4, child: const _Badge(Icons.download_done_rounded, key: Key('downloaded-badge')))
                                : const SizedBox.shrink(),
                          ),
                          if (e.post.media.length > 1 && !grouped)
                            const Positioned(left: 4, top: 4, child: _Badge(Icons.collections_rounded)),
                          if (dup != null && e.index == 0) Positioned(right: 4, bottom: 4, child: DupBadge(dup.length)),
                          // How long ago the post went up (a framed block says it once, in its header).
                          if (e.index == 0 && !grouped && e.post.created > 0)
                            Positioned(right: 4, bottom: dup != null ? 30 : 4, child: _AgePill(e.post.created)),
                        ]),
                      ),
                    );
                  }),
              ]),
            if (_textHits > 0 && Rel.queryText().trim().isNotEmpty)
              SliverToBoxAdapter(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
                  child: Center(
                    child: FilledButton.tonalIcon(
                      key: const Key('show-text-hits'),
                      onPressed: () => applyLayout(PostLayout.card),
                      icon: const Icon(Icons.article_outlined),
                      label: Text('$_textHits matching text post${_textHits == 1 ? '' : 's'}. Show them', textAlign: TextAlign.center),
                    ),
                  ),
                ),
              ),
            SliverToBoxAdapter(
              child: ListFooter(
                loading: !_onlyText && (loading || _dbLoading),
                error: _onlyText ? null : error,
                done: _onlyText || (done && !_dbMore && !_capMore),
                empty: entries.isEmpty && _textHits == 0,
                searching: isSubSearch(effectiveSource()) && Rel.queryText().trim().isNotEmpty,
                checkedTo: isSubSearch(effectiveSource()) ? oldestLabel(_all) : null,
                widerLabel: widerQuery(effectiveSource(), searchQuery.value) == null ? null : 'Search all of r/${subParts(effectiveSource()).sub} for "${searchQuery.value.trim()}"',
                onWider: () => searchWider(effectiveSource()),
                onMore: () => _more(tapped: true),
                doneChild: _onlyText
                    ? TextButton.icon(key: const Key('text-layout'), onPressed: () => applyLayout(PostLayout.card), icon: const Icon(Icons.view_agenda_outlined), label: const Text('Text posts show in Card / Compact layout'))
                    : Text(entries.isEmpty ? (_all.isEmpty ? (deep ? 'No archived posts' : 'No media here') : (_all.every((p) => p.media.isEmpty) ? 'All posts are text, no media' : 'Nothing matches these filters')) : 'No more posts', textAlign: TextAlign.center),
              ),
            ),
            SliverToBoxAdapter(child: SizedBox(height: MediaQuery.paddingOf(context).bottom + 4)),
          ],
        ),
        ),
      ),
        if (_away || _waiting > 0)
          Positioned(
            right: 14,
            bottom: MediaQuery.paddingOf(context).bottom + 14,
            child: TopPill(waiting: _waiting, newest: _waitingNewest, onTap: _toTop),
          ),
      ]),
    );
  }
}

/// Posts in [loaded] newer than [newest] (epoch seconds): what the "new posts" pill counts.
@visibleForTesting
/// How far down (px) still counts as the top: new posts go straight in there; further down they wait.
const atTop = 40.0;

/// Posts held back while you're scrolled down: not among the [keep] shown, and not older than the oldest shown
/// ([oldest]; older ones join at the bottom). Includes posts filling a gap below the newest one shown.
int heldCount(Iterable<Post> loaded, Set<String> keep, int oldest) =>
    loaded.where((p) => !keep.contains(p.id) && p.created >= oldest).length;

/// "3 new posts · newest 2h": how many wait at the top, and how fresh the newest is (the archive runs hours behind).
@visibleForTesting
String pillText(int waiting, int newest, {DateTime? now}) {
  final a = newest > 0 ? shortAge(newest, now: now) : '';
  return '$waiting new post${waiting == 1 ? '' : 's'}${a.isEmpty ? '' : ' · newest ${a == 'now' ? 'just now' : a}'}';
}

/// Floating over a scrolled-down grid: an up arrow back to the top, or "12 new posts" once new ones wait there.
class TopPill extends StatelessWidget {
  final int waiting;
  /// The newest waiting post's created_utc (seconds), for "· newest 2h"; 0: not shown.
  final int newest;
  final VoidCallback onTap;
  const TopPill({super.key, required this.waiting, this.newest = 0, required this.onTap});
  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Material(
      color: waiting > 0 ? cs.primary : cs.surfaceContainerHigh.withValues(alpha: 0.92),
      elevation: 4,
      shape: const StadiumBorder(),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        key: Key(waiting > 0 ? 'new-posts' : 'jump-top'),
        onTap: onTap,
        child: Padding(
          padding: EdgeInsets.symmetric(horizontal: waiting > 0 ? 14 : 10, vertical: 10),
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            Icon(Icons.arrow_upward_rounded, size: 20, color: waiting > 0 ? cs.onPrimary : cs.onSurface),
            if (waiting > 0) ...[
              const SizedBox(width: 6),
              Text(pillText(waiting, newest), style: TextStyle(color: cs.onPrimary, fontWeight: FontWeight.w600)),
            ],
          ]),
        ),
      ),
    );
  }
}

class _Header extends SliverPersistentHeaderDelegate {
  final String label, count;
  final ColorScheme cs;
  _Header(this.label, this.count, this.cs);
  @override
  double get maxExtent => _headerH;
  @override
  double get minExtent => _headerH;
  @override
  bool shouldRebuild(_Header o) => o.label != label || o.count != count || o.cs != cs;
  @override
  Widget build(BuildContext context, double shrink, bool overlaps) => Container(
        // Opaque: a framed block's own header line scrolls under this one and must not show through.
        color: cs.surface,
        padding: const EdgeInsets.symmetric(horizontal: 12),
        alignment: Alignment.centerLeft,
        child: Row(children: [
          Container(width: 4, height: 16, color: cs.primary),
          const SizedBox(width: 8),
          Text(label, style: const TextStyle(fontWeight: FontWeight.w600)),
          const Spacer(),
          Text(count, style: TextStyle(color: cs.onSurfaceVariant, fontSize: 12)),
        ]),
      );
}

/// Posts a feed shows per step (more join as you scroll near the end).
const resultStep = 500;

/// The first [cap] of [shown], and whether more are waiting.
(List<Post>, bool) capResults(List<Post> shown, int cap) => shown.length > cap ? (shown.sublist(0, cap), true) : (shown, false);

/// Header line of a framed block: who posted it, where, and how many pictures.
class _GroupHeader extends StatelessWidget {
  final Post post;
  final int count;
  final VoidCallback onTap;
  const _GroupHeader(this.post, this.count, {required this.onTap});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final sub = showTileSub(effectiveSource(), post.subreddit) ? ' · r/${post.subreddit}' : '';
    return InkWell(
      onTap: onTap,
      child: Row(children: [
        Icon(Icons.collections_rounded, size: 16, color: cs.primary),
        const SizedBox(width: 6),
        Expanded(
          child: Text('u/${post.author}$sub',
              key: const Key('group-header'),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: cs.onSurface)),
        ),
        Text('$count items${post.created > 0 ? ' · ${shortAge(post.created)}' : ''}', style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
        const SizedBox(width: 4),
      ]),
    );
  }
}

class _AgePill extends StatelessWidget {
  final int created;
  const _AgePill(this.created);
  @override
  Widget build(BuildContext context) => Container(
        key: const Key('age-pill'),
        padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
        decoration: BoxDecoration(color: Colors.black54, borderRadius: BorderRadius.circular(6)),
        child: Text(shortAge(created), style: const TextStyle(color: Colors.white, fontSize: 11, fontWeight: FontWeight.w600)),
      );
}

class _Badge extends StatelessWidget {
  final IconData icon;
  const _Badge(this.icon, {super.key});
  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.all(2),
        decoration: BoxDecoration(color: Colors.black54, borderRadius: BorderRadius.circular(6)),
        child: Icon(icon, color: Colors.white, size: 16),
      );
}

/// Above search results: the followed channel the search named, while the refresher checks it for new posts
/// (spinner), then what it found (new posts and pictures, with Update), that it's up to date, or why it failed.
class SearchedChannelRow extends StatefulWidget {
  final String source;
  final Follow channel;
  final VoidCallback onUpdate, onRetry, onDone;
  const SearchedChannelRow({super.key, required this.source, required this.channel, required this.onUpdate, required this.onRetry, required this.onDone});
  @override
  State<SearchedChannelRow> createState() => _SearchedChannelRowState();
}

class _SearchedChannelRowState extends State<SearchedChannelRow> {
  Timer? _hide;

  @override
  void dispose() {
    _hide?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: Listenable.merge([Following.checking, Following.lastCheck]),
        builder: (context, _) {
          final cs = Theme.of(context).colorScheme;
          final k = widget.channel.key, name = widget.channel.label;
          final last = Following.lastCheck.value;
          final busy = Following.checking.value == k;
          final waiting = !busy && Following.queued(widget.source, k);
          Widget row(Widget lead, String text, {Widget? action}) => Padding(
                padding: const EdgeInsets.fromLTRB(16, 6, 8, 0),
                child: Row(key: const Key('searched-channel'), children: [
                  SizedBox(width: 18, height: 18, child: Center(child: lead)),
                  const SizedBox(width: 10),
                  Expanded(child: Text(text, style: const TextStyle(fontSize: 13))),
                  ?action,
                ]),
              );
          const spin = SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2));
          if (busy) return row(spin, 'Checking $name for new posts…');
          if (waiting) return row(spin, 'Waiting to check $name…');
          if (last == null || last.key != k) return const SizedBox.shrink();
          if (last.error != null) {
            return row(Icon(Icons.error_outline, size: 18, color: cs.error), "Couldn't check $name: ${last.error}",
                action: TextButton(key: const Key('searched-retry'), onPressed: widget.onRetry, child: const Text('Retry')));
          }
          if (last.posts == 0) {
            _hide ??= Timer(const Duration(seconds: 4), widget.onDone);
            return row(Icon(Icons.check_circle_outline, size: 18, color: cs.primary), '$name is up to date');
          }
          final m = last.media == 1 ? '1 picture or video' : '${last.media} pictures and videos';
          return row(Icon(Icons.fiber_new_outlined, size: 18, color: cs.primary),
              'Found ${last.posts} new post${last.posts == 1 ? '' : 's'} ($m) in $name',
              action: TextButton(key: const Key('searched-update'), onPressed: () {
                widget.onUpdate();
                widget.onDone();
              }, child: const Text('Update')));
        },
      );
}
