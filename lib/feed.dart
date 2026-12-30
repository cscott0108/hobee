import 'archive_lag.dart';
import 'app_active.dart';
import 'following.dart';
import 'saved_ui.dart';
import 'keyword_ui.dart';
import 'dart:async';
import 'dart:math';
import 'package:flutter/material.dart';
import 'list_footer.dart';
import 'glass.dart';
import 'api.dart';
import 'archive.dart';
import 'archive_ui.dart';
import 'db.dart';
import 'dedupe.dart';
import 'filters.dart';
import 'find_ui.dart';
import 'load_status_bar.dart';
import 'models.dart';
import 'source_bar.dart';
import 'viewer.dart';
import 'sub_search.dart';
import 'removed_media.dart';

class FeedScreen extends StatefulWidget {
  final String? title;
  final bool sources;
  final Widget? leading;
  final List<Widget> actions;
  final Widget? header;
  final VoidCallback? onTitleTap;
  /// Shows this source's loading in a bar that drops down above the search row (see [LoadStatus]).
  final String? statusSource;
  const FeedScreen({super.key, this.title, this.sources = true, this.leading, this.actions = const [], this.header, this.onTitleTap, this.statusSource});
  @override
  State<FeedScreen> createState() => _FeedScreenState();
}

class _FeedScreenState extends State<FeedScreen> {
  LoadStatus? _status;

  void _makeStatus() {
    _status?.dispose();
    final src = widget.statusSource;
    _status = src == null ? null : LoadStatus(src);
  }

  @override
  void didUpdateWidget(covariant FeedScreen old) {
    super.didUpdateWidget(old);
    if (old.statusSource != widget.statusSource) _makeStatus();
  }

  final sc = ScrollController();
  final pc = PageController();

  void _open(int i) => Navigator.push(context, MaterialPageRoute(builder: (_) => Viewer(entries: flatten(posts), start: flatten(posts.sublist(0, i)).length))).then((_) => _apply());
  List<Post> _all = [];
  List<Post> posts = [];
  Map<String, List<Post>> copies = {};

  List<Post> _filter(List<Post> all) {
    var shown = filterAndCount(all);
    var cp = <String, List<Post>>{};
    if (isFollowing(effectiveSource())) shown = Following.applyKind(shown, effectiveSource());
    if (dupesOn && !textish) (shown, cp) = Dedupe.collapse(shown);
    copies = cp;
    return shown;
  }
  Timer? _applyT;
  void _applySoon() {
    _applyT?.cancel();
    _applyT = Timer(const Duration(milliseconds: 150), _apply);
  }

  bool loading = false, done = false;
  String? error;

  bool _active = true;
  String? _loaded;
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final a = TickerMode.valuesOf(context).enabled;
    if (a && !_active) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        if (_loaded != effectiveSource()) { _load(); } else { _apply(); }
      });
    }
    _active = a;
  }

  @override
  void initState() {
    super.initState();
    _makeStatus();
    currentSource.addListener(_load);
    subSort.addListener(_load);
    viewFilters.addListener(_applySoon);
    Dedupe.version.addListener(_applySoon);
    followingKind.addListener(_applySoon);
    Following.version.addListener(_folSaved);
    postLayout.addListener(_apply);
    sc.addListener(() {
      if (sc.position.pixels > sc.position.maxScrollExtent - 800) _more();
    });
    _load();
  }

  @override
  void dispose() {
    _status?.dispose();
    currentSource.removeListener(_load);
    subSort.removeListener(_load);
    viewFilters.removeListener(_applySoon);
    _applyT?.cancel();
    Dedupe.version.removeListener(_applySoon);
    followingKind.removeListener(_applySoon);
    Following.version.removeListener(_folSaved);
    _folT?.cancel();
    postLayout.removeListener(_apply);
    super.dispose();
  }

  Timer? _folT;
  final _folScreen = WhenOnScreen();
  void _folSaved() {
    if (!mounted || !isFollowing(effectiveSource())) return;
    if (!_folScreen.run(_folSaved)) return; // nobody sees the list: reload it once, on return
    _folT ??= Timer(Duration(milliseconds: _count > Db.windowMin ? 4000 : 1500), () {
      _folT = null;
      if (!mounted) return;
      if (_job != null) return _folSaved(); // still reading: reload after that, not on top of it
      _load();
    });
  }

  // Big lists are read the way the grid reads them: the newest [Db.windowStep] posts, then the next ones from the
  // database as you scroll. Reading all of a Following list, again for every batch an update saved, took over 1 GB
  // of memory and made everything stutter.
  static const _matchStep = 2000, _autoLimit = 3000;
  bool _dbMore = false;
  int _count = 0, _matchCap = _matchStep;
  String? _allSrc, _readKey;
  Future<void>? _job;

  /// What a big list is searched for by the database (null: no search or dates, or a search too short for that).
  String? get _wantKey => _count > Db.windowMin && (dateRange.value != null || (Rel.queryText().trim().isNotEmpty && dbSearchUsable(Rel.queryText())))
      ? '${Rel.queryText()}|${dateRange.value}'
      : null;

  /// Reads the posts to show, one read at a time; [grow] adds the next ones below.
  Future<void> _fromDb({bool grow = false}) {
    final before = _job;
    late final Future<void> mine;
    mine = () async {
      if (before != null) await before.catchError((_) {});
      await _read(grow);
    }().whenComplete(() {
      if (!identical(_job, mine)) return;
      _job = null;
      if (mounted) setState(() {});
    });
    return _job = mine;
  }

  Future<void> _read(bool grow) async {
    final src = effectiveSource();
    _count = await Db.count(src);
    final key = _wantKey;
    final same = src == _allSrc && key == _readKey;
    final (kind, limit) = Db.windowRead(count: _count, shown: _all.length, sameWindow: same, needAll: key != null, grow: grow);
    List<Post> all, fresh;
    var more = false;
    if (key != null) {
      final q = dbSearch(Rel.queryText());
      final r = dateRange.value;
      final cap = !same ? _matchStep : (grow ? _matchCap + _matchStep : _matchCap);
      (all, more) = await Db.loadMatchingCapped(src,
          anyOf: q.anyOf, author: q.author, sub: q.sub,
          from: r == null ? null : r.start.millisecondsSinceEpoch ~/ 1000,
          to: r == null ? null : r.end.add(const Duration(days: 1)).millisecondsSinceEpoch ~/ 1000,
          cap: cap);
      _matchCap = cap;
      fresh = all;
    } else {
      switch (kind) {
        case WindowRead.all:
          all = fresh = await Db.load(src);
        case WindowRead.next:
          fresh = await Db.loadPage(src, limit: limit, created: _all.last.created, id: _all.last.id);
          all = [..._all, ...fresh];
          more = fresh.length == limit;
        case WindowRead.window:
          all = fresh = await Db.loadPage(src, limit: limit);
          more = all.length < _count;
      }
    }
    await Dedupe.warm(fresh);
    final (_, d) = await Db.cursor(src);
    if (!mounted || src != effectiveSource()) return;
    setState(() {
      _all = all;
      _allSrc = src;
      _readKey = key;
      _dbMore = more;
      done = d;
      posts = _filter(all);
    });
  }

  /// Too few posts to scroll (a filter hides most of them): look further down the saved ones.
  void _fill() {
    if (!mounted || !_active || !_dbMore || _job != null || posts.length >= 30 || _all.length >= _autoLimit) return;
    _more();
  }

  Future<void> _load() async {
    if (!_active) return;
    final src = effectiveSource();
    _loaded = src;
    if (_allSrc != src) {
      // Another page's posts: nothing of theirs stays while this one's are read.
      _all = [];
      posts = [];
      _dbMore = false;
    }
    final reading = _fromDb();
    // Shows the spinner. Called while the page is still being built (initState), it is drawn that way anyway.
    WidgetsBinding.instance.addPostFrameCallback((_) { if (mounted && _job != null) setState(() {}); });
    await reading;
    if (!mounted || src != effectiveSource()) return;
    setState(() => error = null);
    if (_wantKey != _readKey) return _load(); // searched for something else meanwhile
    if (_all.isEmpty && _readKey == null) { _more(); } else { _fill(); }
  }

  int _bg = 0;
  DateTime _bgStart = DateTime.now();
  Future<void> _more({bool auto = false}) async {
    if (_dbMore) {
      // Saved posts first: the next ones from the database.
      if (_job != null) return;
      await _fromDb(grow: true);
      _fill();
      return;
    }
    if (loading || done) return;
    if (!auto) { _bg = 0; _bgStart = DateTime.now(); }
    setState(() { loading = true; error = null; });
    final src = effectiveSource();
    var switched = false;
    try {
      await Api.fetchMore(src).timeout(const Duration(seconds: 120), onTimeout: () => throw TimeoutException('No response in 2 minutes, tap Retry'));
      if (src == effectiveSource()) { await _fromDb(); }
      if (src != effectiveSource()) switched = true;
    } catch (e) {
      if (src == effectiveSource()) error = 'Couldn\'t load more: ${'$e'.replaceFirst('Exception: ', '')}';
    } finally {
      if (mounted) setState(() => loading = false);
    }
    // Source changed while this page was loading: the new source's first page was skipped by the guard.
    if (switched && mounted && _all.isEmpty) { _more(); return; }
    // Search on a subreddit: keep paging older posts for a while instead of making the user tap.
    if (mounted && !done && error == null && src == effectiveSource() && isSubSearch(src) && Rel.queryText().trim().isNotEmpty &&
        keepSearching(shown: posts.length, pages: _bg, spent: DateTime.now().difference(_bgStart))) {
      _bg++;
      await _more(auto: true);
    }
  }

  Future<void> _refresh() async {
    try {
      await Api.fetchMore(effectiveSource(), fromStart: true);
      if (mounted) setState(() => error = null);
    } catch (e) {
      if (mounted) setState(() => error = 'Refresh failed: ${'$e'.replaceFirst('Exception: ', '')}');
    }
    await _load();
  }

  void _apply() {
    if (!_active || !mounted) return;
    if (_job == null && _allSrc == effectiveSource() && _wantKey != _readKey) {
      _load(); // a search or dates look through the whole list, not just the posts read so far
      return;
    }
    setState(() => posts = _filter(_all));
    _fill();
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final deep = isDeep(effectiveSource());
    _status?.fit(context);
    // Rebuilt as the loading bar drops down, so the top bar and the list's top padding grow with it.
    return ListenableBuilder(listenable: Listenable.merge([_status]), builder: (_, _) => Scaffold(
      extendBodyBehindAppBar: true,
      extendBody: true,
      backgroundColor: Colors.transparent,
      appBar: AppBar(flexibleSpace: const GlassBar(), 
        leading: widget.leading,
        title: TitleButton(widget.title ?? 'Hobees', onTap: widget.onTitleTap),
        actions: [
          ...widget.actions,
          const GalleryButton(),
          IconButton(
            tooltip: 'More', icon: const Icon(Icons.more_vert),
            onPressed: () => showActionsSheet(context,
                onRefresh: _refresh,
                onTop: () {
                  if (sc.hasClients) sc.animateTo(0, duration: const Duration(milliseconds: 300), curve: Curves.easeOut);
                  if (pc.hasClients) pc.jumpToPage(0);
                },
                onRandom: () {
                  if (posts.isEmpty) return;
                  _open(Random().nextInt(posts.length));
                }),
          ),
        ],
        bottom: SourceAndFilterBar(sources: widget.sources, status: _status),
      ),
      // Measured inside the Scaffold, where the search and filter rows count as part of the top bar: measured outside,
      // the first posts and the page's own chips sat behind them.
      body: Builder(builder: (context) => RefreshIndicator(
        onRefresh: _refresh,
        child: postLayout.value == PostLayout.slides ? _slides(cs) : ListView.builder(
          controller: sc,
          padding: bodyPadding(context, h: 0, v: 4),
          itemCount: posts.length + 1 + (deep || widget.header != null || widget.statusSource != null ? 1 : 0),
          itemBuilder: (_, i0) {
            final top = deep || widget.header != null || widget.statusSource != null;
            if (top && i0 == 0) {
              return Column(children: [
                if (widget.statusSource != null) const ArchiveLagNotice(),
                ?widget.header,
                if (deep) DeepStatusPanel(
                all: _all, bulk: false, done: done, bulkPages: 0, oldest: '', error: error,
                onRetry: () async { await Api.fetchMore(effectiveSource(), fromStart: true).catchError((e) { error = '$e'; return 0; }); await _load(); },
                onFetchAll: _more, onCancel: () {},
                onShowText: () => mediaFilter.value = TypeFilter.just(MediaFilter.text),
              ),
              ]);
            }
            final i = top ? i0 - 1 : i0;
            if (i == posts.length) {
              return ListFooter(
                loading: loading || _job != null,
                error: error,
                done: done && !_dbMore,
                empty: posts.isEmpty,
                searching: isSubSearch(effectiveSource()) && Rel.queryText().trim().isNotEmpty,
                checkedTo: isSubSearch(effectiveSource()) ? oldestLabel(_all) : null,
                widerLabel: widerQuery(effectiveSource(), searchQuery.value) == null ? null : 'Search all of r/${subParts(effectiveSource()).sub} for "${searchQuery.value.trim()}"',
                onWider: () => searchWider(effectiveSource()),
                onMore: _more,
                doneChild: Text(posts.isEmpty
                    ? (_all.isEmpty ? 'Nothing here' : (_all.every((p) => p.media.isEmpty) && !textish ? 'All posts are text. Pick the Text filter' : 'Nothing matches these filters'))
                    : 'No more posts', textAlign: TextAlign.center),
              );
            }
            final p = posts[i];
            final m = p.media.isNotEmpty ? p.media.first : null;
            if (postLayout.value == PostLayout.compact) return _compact(p, i, cs);
            final dup = copies[p.id];
            final self = '${p.raw['selftext'] ?? ''}'.trim();
            return Card(
              margin: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
              clipBehavior: Clip.antiAlias,
              color: cs.surface.withValues(alpha: 0.7),
              child: InkWell(
                onTap: m == null
                    ? null
                    : () => _open(i),
                onLongPress: () => showTileMenu(context, p, p.media.isEmpty ? null : p.media.first, dup),
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(12, 6, 12, 3),
                    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      Row(children: [
                        Text('r/${p.subreddit} • ${p.date.toLocal().toString().substring(0, 10)}',
                            style: TextStyle(color: cs.primary, fontSize: 12, fontWeight: FontWeight.w600)),
                        if (isSubSearch(effectiveSource())) ...[
                          Text(' • ', style: TextStyle(color: cs.primary, fontSize: 12)),
                          Flexible(child: AuthorLink(p.author, style: TextStyle(color: cs.primary, fontSize: 12))),
                        ],
                        if (hasStatus(effectiveSource())) ...[const SizedBox(width: 6), StatusBadge(p)],
                        if (dup != null) ...[const SizedBox(width: 6), DupBadge(dup.length)],
                      ]),
                      const SizedBox(height: 4),
                      HighlightText(p.title, style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w500)),
                      WhyMatched(p.id),
                      if (RemovedMedia.has(p.id)) ...[
                        const SizedBox(height: 6),
                        Row(key: const Key('media-removed'), children: [
                          Icon(Icons.hide_image_outlined, size: 16, color: cs.onSurfaceVariant),
                          const SizedBox(width: 6),
                          Text('Media removed from its host', style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
                        ]),
                      ],
                      if (m == null && self.isNotEmpty) ...[
                        const SizedBox(height: 6),
                        HighlightText(self, maxLines: 8, style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant)),
                      ],
                    ]),
                  ),
                  if (m != null && m.thumb.isNotEmpty)
                    Stack(children: [
                      ConstrainedBox(
                        constraints: const BoxConstraints(maxHeight: 420),
                        child: isDeep(effectiveSource())
                            ? SizedBox(width: double.infinity, height: 300, child: ArchiveImage(key: ValueKey(m.thumb), post: p, item: m, deep: true))
                            : Image.network(m.thumb, width: double.infinity, fit: BoxFit.cover, cacheWidth: 1080, semanticLabel: p.title,
                                // Hold some space while loading so the list doesn't jump as images arrive.
                                loadingBuilder: (_, child, prog) => prog == null ? child : Container(height: 220, color: cs.surfaceContainerHighest, alignment: Alignment.center,
                                    child: const SizedBox(width: 22, height: 22, child: CircularProgressIndicator(strokeWidth: 2))),
                                errorBuilder: (_, _, _) => Container(height: 120, color: cs.surfaceContainerHighest, alignment: Alignment.center,
                                    child: Icon(Icons.broken_image_outlined, color: cs.onSurfaceVariant, semanticLabel: 'Image failed to load'))),
                      ),
                      if (m.type != MediaType.image)
                        const Positioned.fill(child: Center(child: Icon(Icons.play_circle_fill, size: 56, color: Colors.white))),
                      if (p.media.length > 1)
                        Positioned(
                          right: 8, top: 8,
                          child: Chip(label: Text('1/${p.media.length}'), visualDensity: VisualDensity.compact),
                        ),
                    ]),
                ]),
              ),
            );
          },
        ),
      )),
    ));
  }

  Widget _compact(Post p, int i, ColorScheme cs) {
    final read = readIds.contains(p.id);
    if (p.media.isEmpty) {
      return ListTile(
        leading: Icon(RemovedMedia.has(p.id) ? Icons.hide_image_outlined : Icons.notes),
        title: HighlightText(p.title, maxLines: 2, style: TextStyle(fontSize: 14, color: read ? cs.onSurfaceVariant : null)),
        onLongPress: () => showTileMenu(context, p, null, null),
        subtitle: Text('r/${p.subreddit} • ${p.date.toLocal().toString().substring(0, 10)}', style: TextStyle(color: cs.primary, fontSize: 12)),
        trailing: hasStatus(effectiveSource()) ? StatusBadge(p) : null,
      );
    }
    final m = p.media.first;
    final dup = copies[p.id];
    return InkWell(
      onTap: () => _open(i),
      onLongPress: () => showTileMenu(context, p, p.media.isEmpty ? null : p.media.first, dup),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 3),
        child: Row(children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(8),
            child: SizedBox(
              width: 64, height: 64,
              child: Stack(fit: StackFit.expand, children: [
                if (isDeep(effectiveSource()))
                  ArchiveImage(key: ValueKey(m.thumb), post: p, item: m, cacheWidth: 160, deep: true)
                else
                m.thumb.isEmpty
                    ? Container(color: cs.surfaceContainerHighest)
                    : Image.network(m.thumb, fit: BoxFit.cover, cacheWidth: 160, errorBuilder: (_, _, _) => Container(color: cs.surfaceContainerHighest)),
                if (m.type != MediaType.image) const Center(child: Icon(Icons.play_circle_fill, color: Colors.white, size: 24)),
                if (p.media.length > 1) const Positioned(right: 2, top: 2, child: Icon(Icons.collections, color: Colors.white, size: 14)),
                if (dup != null) Positioned(left: 2, bottom: 2, child: DupBadge(dup.length)),
              ]),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              HighlightText(p.title, maxLines: 2,
                  style: TextStyle(fontSize: 14, fontWeight: FontWeight.w500, color: read ? cs.onSurfaceVariant : null)),
              const SizedBox(height: 4),
              Text('r/${p.subreddit} • ${p.date.toLocal().toString().substring(0, 10)}', style: TextStyle(color: cs.primary, fontSize: 12)),
            ]),
          ),
        ]),
      ),
    );
  }

  Widget _slides(ColorScheme cs) {
    final posts = this.posts.where((p) => p.media.isNotEmpty).toList();
    if (posts.isEmpty) {
      return ListView(children: [Padding(padding: const EdgeInsets.all(48), child: Center(child: loading || _job != null ? const CircularProgressIndicator() : const Text('Nothing here')))]);
    }
    return PageView.builder(
      controller: pc,
      scrollDirection: Axis.vertical,
      itemCount: posts.length,
      onPageChanged: (i) {
        markRead(posts[i].id);
        if (i >= posts.length - 3) _more();
      },
      itemBuilder: (_, i) {
        final p = posts[i];
        final m = p.media.first;
        final img = m.type == MediaType.image ? m.url : m.thumb;
        return GestureDetector(
          onTap: () => _open(i),
          onLongPress: () => showTileMenu(context, p, m, copies[p.id]),
          child: Container(
            color: Colors.black,
            child: Stack(fit: StackFit.expand, children: [
              if (img.isNotEmpty) Image.network(img, fit: BoxFit.contain, errorBuilder: (_, _, _) => const SizedBox()),
              if (m.type != MediaType.image) const Center(child: Icon(Icons.play_circle_fill, color: Colors.white70, size: 72)),
              Positioned(
                left: 0, right: 0, bottom: 0,
                child: Container(
                  padding: const EdgeInsets.fromLTRB(16, 32, 16, 16),
                  decoration: const BoxDecoration(gradient: LinearGradient(begin: Alignment.topCenter, end: Alignment.bottomCenter, colors: [Colors.transparent, Colors.black87])),
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
                    Text('r/${p.subreddit}${p.media.length > 1 ? ' • ${p.media.length} items' : ''}', style: TextStyle(color: cs.primary, fontWeight: FontWeight.w600, fontSize: 12)),
                    const SizedBox(height: 4),
                    HighlightText(p.title, style: const TextStyle(color: Colors.white, fontSize: 15)),
                  ]),
                ),
              ),
            ]),
          ),
        );
      },
    );
  }
}
