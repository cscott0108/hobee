import 'dart:io';
import 'package:flutter/material.dart';
import 'glass.dart';
import 'perf_log.dart';
import 'package:photo_view/photo_view.dart';
import 'package:url_launcher/url_launcher.dart';
import 'accounts.dart';
import 'age.dart';
import 'archive.dart';
import 'archive_ui.dart';
import 'clean_image.dart';
import 'download.dart';
import 'download_dupes.dart';
import 'download_dupes_ui.dart';
import 'downloaded.dart';
import 'filters.dart';
import 'following.dart';
import 'models.dart';
import 'player.dart';
import 'saved.dart';
import 'screen_awake.dart';
import 'source_bar.dart';
import 'sub_users.dart';
import 'viewer_back.dart';
import 'removed_media.dart';
import 'nav.dart';
import 'gallery_fill.dart';

const viewerUserAgent = 'android:io.github.cscott0108.hobees:v$appVersion (gallery app)';

class Entry {
  final Post post;
  final MediaItem item;
  final int index;
  Entry(this.post, this.item, this.index);
}

List<Entry> flatten(List<Post> posts) => [
      for (final p in posts)
        for (var i = 0; i < p.media.length; i++) Entry(p, p.media[i], i)
    ];

class Viewer extends StatefulWidget {
  final List<Entry> entries;
  final int start;
  /// Toolbar buttons in place of Download / Open in browser (the Hobees gallery uses its own).
  final List<Widget> Function(BuildContext context, Entry e)? actions;
  /// Saved files on the phone: not marked read, not counted as interest.
  final bool local;
  const Viewer({super.key, required this.entries, required this.start, this.actions, this.local = false});
  @override
  State<Viewer> createState() => _ViewerState();
}

class _ViewerState extends State<Viewer> {
  /// The pages; a gallery that came with only its first picture gets the rest once they're read.
  late List<Entry> entries = widget.entries;
  late final PageController pc = PageController(initialPage: widget.start);
  late int cur = widget.start;
  bool chrome = true;
  final _panelKey = GlobalKey();

  /// Tell the video player how tall the bottom info panel is, so its controls sit above it.
  void _reportPanel() {
    final h = chrome ? (_panelKey.currentContext?.size?.height ?? 0.0) : 0.0;
    if (viewerChromeInset.value != h) viewerChromeInset.value = h;
  }

  @override
  void dispose() {
    // After this frame, once the pages are gone: their pictures can then really be freed.
    WidgetsBinding.instance.addPostFrameCallback((_) => releaseViewerImages());
    ViewerBack.unregister(this);
    viewerZoomed.removeListener(_zoomChanged);
    GalleryFill.filled.removeListener(_galleryFilled);
    videoControlsShown.removeListener(_videoUi);
    ScreenAwake.viewerClosed();
    viewerChromeInset.value = 0;
    viewerZoomed.value = false;
    super.dispose();
  }

  /// A gallery's pictures came in: its one page becomes one per picture, and this stays on the same post.
  void _galleryFilled() {
    final q = GalleryFill.filled.value;
    if (q == null || !mounted || widget.local) return;
    final first = entries.indexWhere((e) => e.post.id == q.id);
    if (first < 0) return;
    var end = first;
    while (end < entries.length && entries[end].post.id == q.id) {
      end++;
    }
    final added = q.media.length - (end - first);
    if (added <= 0) return;
    setState(() {
      entries = [...entries.sublist(0, first), for (var i = 0; i < q.media.length; i++) Entry(q, q.media[i], i), ...entries.sublist(end)];
      if (cur >= end) {
        cur += added;
        pc.jumpToPage(cur);
      }
    });
  }

  void _zoomChanged() {
    // Zoomed in: hide the panels so the picture isn't re-blurred behind them on every frame; for videos also
    // stop the page swipe (pictures hand the swipe back to the pager at their edges themselves).
    if (viewerZoomed.value && chrome) chrome = false;
    // Zoomed back out of a video: the panels come back with its controls.
    if (!viewerZoomed.value && _isVideo(cur)) chrome = videoControlsShown.value;
    if (mounted) setState(() {});
  }

  bool _isVideo(int i) => entries[i].item.type == MediaType.video && !entries[i].item.external;

  /// Videos take every tap (to show their controls), so the panels follow the controls instead.
  void _videoUi() {
    if (!mounted || !_isVideo(cur) || viewerZoomed.value) return;
    setState(() => chrome = videoControlsShown.value);
  }

  @override
  void initState() {
    super.initState();
    viewerZoomed.value = false;
    viewerZoomed.addListener(_zoomChanged);
    GalleryFill.filled.addListener(_galleryFilled);
    if (!widget.local) GalleryFill.want(entries[widget.start].post, now: true);
    videoControlsShown.value = true;
    videoControlsShown.addListener(_videoUi);
    ScreenAwake.viewerOpened();
    PerfLog.soon('viewer');
    if (!widget.local) {
      markRead(entries[widget.start].post.id);
      Interest.opened(entries[widget.start].post);
    }
    WidgetsBinding.instance.addPostFrameCallback((_) => _prefetch(widget.start));
    // Opening a user or subreddit from here: back comes back to this picture.
    if (!widget.local) ViewerBack.register(this, () => (entries: entries, index: cur));
  }

  Future<void> _download({bool all = false}) async {
    final e = entries[cur];
    var items = all ? e.post.media : [e.item];
    final m = ScaffoldMessenger.of(context);
    // Anything that looks like an earlier download is shown side by side first.
    final dups = <DupMatch?>[];
    for (final it in items) {
      DupMatch? d;
      try {
        d = await DownloadDupes.find(it);
      } catch (_) {}
      dups.add(d);
    }
    if (!mounted) return;
    if (dups.any((d) => d != null)) {
      if (items.length == 1) {
        if (!await confirmDuplicate(context, items.single, e.post, dups.single!)) return;
      } else {
        final c = await confirmDuplicates(context, [for (var i = 0; i < items.length; i++) if (dups[i] != null) (items[i], dups[i]!)], items.length);
        if (c == null) return;
        if (c == DupChoice.skip) items = [for (var i = 0; i < items.length; i++) if (dups[i] == null) items[i]];
      }
      if (items.isEmpty) {
        m.showSnackBar(const SnackBar(content: Text('Nothing new to download')));
        return;
      }
    }
    // The download button spins while these download (the bottom message could vanish before you saw it).
    var ok = 0;
    Future<void> one(MediaItem it) async {
      try {
        await Downloader.save(it, e.post, profile: followingProfile(effectiveSource()));
        ok++;
        if (ok == 1) Interest.downloaded(e.post);
      } on MediaRemoved {
        // The host only serves a "removed" placeholder: never saved as if real. Offer the grid's thumbnail.
        if (!mounted || !it.thumb.startsWith('http') || !await _offerThumb(it)) {
          m.showSnackBar(const SnackBar(content: Text('Not saved: it was removed from its host')));
          return;
        }
        try {
          await Downloader.saveThumb(it, e.post, profile: followingProfile(effectiveSource()));
          ok++;
        } catch (err) {
          m.showSnackBar(SnackBar(content: Text('Failed: $err')));
        }
      } catch (err) {
        m.showSnackBar(SnackBar(content: Text('Failed: $err')));
      }
    }

    Downloader.queue([for (final it in items) it.url]);
    Future<void> each() async {
      for (final it in items) {
        await Downloader.tracking(it.url, () => one(it));
      }
    }
    // Download all: only its own button spins; the single one stays as it was.
    await (all ? Downloader.bulkFor(e.post.id, each) : each());
    m.showSnackBar(SnackBar(content: Text('Saved $ok/${items.length} to ${saveTo.value == SaveTo.phone ? 'the phone gallery' : 'Hobees gallery'}')));
  }

  /// Removed at its host: save the thumbnail instead? (true = save it)
  Future<bool> _offerThumb(MediaItem it) async =>
      await showDialog<bool>(
        context: context,
        builder: (c) => AlertDialog(
          title: const Text('Removed from its host'),
          content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            const Text('The full picture is gone; the host only sends a "removed" placeholder. '
                'Save the thumbnail instead? It\'s smaller and lower quality.'),
            const SizedBox(height: 12),
            Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 180),
                child: Image(image: gridThumbProvider(it.thumb), errorBuilder: (_, _, _) => const SizedBox()),
              ),
            ),
          ]),
          actions: [
            TextButton(key: const Key('thumb-cancel'), onPressed: () => Navigator.pop(c, false), child: const Text('Cancel')),
            FilledButton(key: const Key('thumb-save'), onPressed: () => Navigator.pop(c, true), child: const Text('Save thumbnail')),
          ],
        ),
      ) ??
      false;

  /// [goneId]: the post to mark gone if every URL answers 404/410, so 'Hide gone images' drops its tile.
  Widget _photo(String url, MediaItem it, {String? goneId}) => PhotoFallback(
      key: ValueKey('${it.url}|${it.thumb}'),
      onRemoved: goneId == null ? null : () => MediaCheck.markGone(goneId),
      urls: [url, it.full, it.url, ?it.preview, it.thumb],
      animated: it.type == MediaType.gif,
      placeholder: it.thumb.startsWith('http') || isLocalPath(it.thumb) ? gridThumbProvider(it.thumb) : null);

  /// Start decoding the next images' originals so swiping to them is instant. Same provider and size cap as
  /// the viewer, so the decoded image is reused from the cache. Errors are ignored here; the page retries.
  void _prefetch(int from) {
    if (!mounted || !prefetchAhead.value) return;
    final maxPx = viewerMaxPx(context);
    final deep = isDeep(currentSource.value);
    for (final k in prefetchTargets(entries, from)) {
      final e = entries[k];
      final url = deep ? MediaCheck.resolve(e.post, e.item) : Future<String?>.value(e.item.full);
      url.then((u) {
        if (mounted && u != null && u.startsWith('http')) precacheImage(viewerProvider(u, maxPx), context, onError: (_, _) {});
      }, onError: (_) {});
    }
  }

  @override
  Widget build(BuildContext context) {
    final e = entries[cur];
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _reportPanel();
    });
    return Scaffold(
      backgroundColor: Colors.black,
      extendBodyBehindAppBar: true,
      appBar: chrome
          ? AppBar(
              backgroundColor: Colors.transparent,
              flexibleSpace: Glass(fill: Colors.black.withValues(alpha: 0.35), border: Border(bottom: BorderSide(color: Colors.white.withValues(alpha: 0.15))), child: const SizedBox.expand()),
              foregroundColor: Colors.white,
              title: Text(e.post.title, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 15)),
              actions: widget.actions?.call(context, e) ?? [
                // A video on its own site has no file to save.
                if (!e.item.external)
                ListenableBuilder(
                  listenable: Listenable.merge([Downloaded.urls, Downloader.active, Downloader.bulk]),
                  builder: (_, _) => Downloader.active.value.contains(e.item.url) && !Downloader.bulk.value.contains(e.post.id)
                      ? const IconButton(
                          key: Key('viewer-downloading'),
                          tooltip: 'Downloading',
                          onPressed: null,
                          icon: SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2.4, color: Colors.white)))
                      : Downloaded.urls.value.contains(e.item.url)
                      ? IconButton(
                          key: const Key('viewer-downloaded'),
                          icon: const Icon(Icons.download_done),
                          tooltip: 'Downloaded (tap to download again)',
                          onPressed: () => _download())
                      : IconButton(icon: const Icon(Icons.download), tooltip: 'Download', onPressed: () => _download()),
                ),
                if (e.post.media.length > 1)
                  ValueListenableBuilder(
                    valueListenable: Downloader.bulk,
                    builder: (_, b, _) => b.contains(e.post.id)
                        ? const IconButton(
                            key: Key('viewer-downloading-all'),
                            tooltip: 'Downloading',
                            onPressed: null,
                            icon: SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2.4, color: Colors.white)))
                        : IconButton(icon: const Icon(Icons.download_for_offline), tooltip: 'Download all', onPressed: () => _download(all: true)),
                  ),
                IconButton(
                    tooltip: 'Open in browser', icon: const Icon(Icons.open_in_new),
                    onPressed: () => launchUrl(Uri.parse('https://www.reddit.com${e.post.permalink}'), mode: LaunchMode.externalApplication)),
                if (!widget.local)
                  PopupMenuButton<String>(
                    key: const Key('viewer-more'),
                    tooltip: 'More',
                    onSelected: (_) {
                      final m = ScaffoldMessenger.of(context);
                      final p = e.post;
                      RemovedMedia.manual(p);
                      Navigator.pop(context); // the post leaves the grid it was opened from
                      showUndo(m, 'Moved to text posts', () => RemovedMedia.restore(p.id));
                    },
                    itemBuilder: (_) => const [
                      PopupMenuItem(
                        value: 'removed',
                        key: Key('viewer-media-removed'),
                        child: ListTile(leading: Icon(Icons.hide_image_outlined), title: Text('Media removed: move to text posts'), contentPadding: EdgeInsets.zero),
                      ),
                    ],
                  ),
              ],
            )
          : null,
      body: GestureDetector(
        onTap: () => setState(() => chrome = !chrome),
        child: Stack(children: [
          // The scope lets a zoomed picture pan to its edge before the pager takes the swipe, instead of
          // both fighting over every move (the sluggish zoom).
          PhotoViewGestureDetectorScope(
           axis: Axis.horizontal,
           child: PageView.builder(
            controller: pc,
            physics: viewerZoomed.value && e.item.type == MediaType.video ? const NeverScrollableScrollPhysics() : null,
            itemCount: entries.length,
            onPageChanged: (i) {
              viewerZoomed.value = false;
              if (!widget.local) {
                GalleryFill.want(entries[i].post, now: true);
                markRead(entries[i].post.id);
                if (entries[i].post.id != entries[cur].post.id) Interest.opened(entries[i].post);
              }
              setState(() {
                cur = i;
                // A video starts with its controls showing, so show the panels with them.
                if (_isVideo(i)) chrome = true;
              });
              if (_isVideo(i)) videoControlsShown.value = true;
              _prefetch(i);
            },
            itemBuilder: (_, i) {
              final it = entries[i].item;
              final gid = widget.local || entries[i].index != 0 ? null : entries[i].post.id;
              if (it.external) return ExternalVideoPage(item: it);
              if (it.type == MediaType.video) {
                final post = entries[i].post;
                return VideoPage(item: it, active: i == cur, onRemoved: widget.local ? null : (code) => RemovedMedia.dead(post, code));
              }
              if (isDeep(currentSource.value) && !isLocalPath(it.url)) {
                return FutureBuilder<String?>(
                  future: MediaCheck.resolve(entries[i].post, it),
                  builder: (_, s) => s.connectionState != ConnectionState.done
                      ? _photo(it.full, it, goneId: gid)
                      : s.hasError // the Wayback Machine is down: not known to be gone
                          ? _photo(it.full, it)
                      : s.data == null
                          ? const MediaGone()
                          : _photo(s.data!, it, goneId: gid),
                );
              }
              return _photo(it.full, it, goneId: gid);
            },
          ),
          ),

          if (chrome)
            Positioned(
              left: 0, right: 0, bottom: 0,
              child: Glass(
                key: _panelKey,
                fill: Colors.black.withValues(alpha: 0.35),
                border: Border(top: BorderSide(color: Colors.white.withValues(alpha: 0.15))),
                child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 10, 16, 28),
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
                  AuthorChip(e.post.author),
                  const SizedBox(height: 6),
                  Row(children: [
                    Flexible(child: SubChip(e.post.subreddit)),
                    const SizedBox(width: 8),
                    Flexible(
                      child: Text(postedWhen(e.post.created) + (e.post.media.length > 1 ? '  •  ${e.index + 1}/${e.post.media.length}' : ''),
                          key: const Key('viewer-when'),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(color: Colors.white70, fontSize: 12)),
                    ),
                  ]),
                ]),
              )),
            ),
        ]),
      ),
    );
  }
}

/// Decode cap for viewer images, on both sides: a picture is shrunk to fit a square as big as the screen's
/// longest side. Some originals are 4000-9000 px and fail to decode on phones, and with only the width capped a
/// tall picture took about 100 MB, so a few swipes used over a gigabyte and the app slowed down.
int viewerMaxPx(BuildContext context) {
  final mq = MediaQuery.of(context);
  return (mq.size.longestSide * mq.devicePixelRatio).clamp(1024, 4096).round();
}

/// The viewer's full-size pictures held in the image cache. They leave it when the viewer closes, so the grid
/// doesn't keep hundreds of megabytes of pictures you've already seen.
final viewerImages = <ImageProvider>{};

/// Drops the viewer's full-size pictures from the image cache.
void releaseViewerImages() {
  for (final p in viewerImages) {
    PaintingBinding.instance.imageCache.evict(p);
  }
  viewerImages.clear();
}

/// Provider the viewer uses for a full-size URL. Prefetch must use the same one so the cache is hit.
/// An animated picture (GIF): the JPEG cleanup reads one frame only, so these skip it.
bool looksAnimated(String u) {
  final p = Uri.tryParse(u);
  return RegExp(r'\.gif$', caseSensitive: false).hasMatch(p?.path ?? u) || p?.queryParameters['format'] == 'gif';
}

ImageProvider viewerProvider(String u, int maxPx, {bool animated = false}) {
  final p = _viewerProvider(u, maxPx, animated: animated);
  viewerImages.add(p);
  return p;
}

ImageProvider _viewerProvider(String u, int maxPx, {bool animated = false}) {
  // Saved files (Hobees gallery) were already cleaned when saved.
  if (isLocalPath(u)) return ResizeImage(FileImage(File(u)), width: maxPx, height: maxPx, policy: ResizeImagePolicy.fit, allowUpscaling: false);
  // Reddit JPEGs: clean up the compression first (blocks, bleeding reds). Same size cap as below.
  if (cleanJpegs.value && !animated && !looksAnimated(u)) return CleanNetworkImage(u, maxPx, headers: const {'User-Agent': viewerUserAgent});
  return ResizeImage(NetworkImage(u, headers: const {'User-Agent': viewerUserAgent}),
      width: maxPx, height: maxPx, policy: ResizeImagePolicy.fit, allowUpscaling: false);
}

/// The grid tile's provider for [thumb] (same as Image.network(thumb, cacheWidth: 360)), so the viewer gets a cache hit.
ImageProvider gridThumbProvider(String thumb) =>
    ResizeImage(isLocalPath(thumb) ? FileImage(File(thumb)) : NetworkImage(thumb), width: 360);

/// Entries worth prefetching after [cur]: the next [ahead] positions, images only.
List<int> prefetchTargets(List<Entry> entries, int cur, {int ahead = 2}) => [
      for (var k = cur + 1; k < entries.length && k <= cur + ahead; k++)
        if (entries[k].item.type == MediaType.image) k
    ];

/// Viewer photo: shows [placeholder] (the cached grid thumbnail) at once, then tries each full-size URL in
/// order (original, preview, thumbnail) and fades in the first that loads.
///
/// 1.3.5 bug: PhotoView's errorBuilder runs on every rebuild of a failed page, and each run scheduled
/// another "next URL" step. One failure could skip several candidates (including the working preview),
/// so the chain ran out and only the retry icon was left. Now each URL has one stream listener and a failure
/// only advances when it belongs to the URL currently shown, decodes are capped to screen size, and retry evicts the image cache.
class PhotoFallback extends StatefulWidget {
  final List<String> urls;
  /// Shown at once (usually the cached grid thumbnail) until a full-size URL has decoded.
  final ImageProvider? placeholder;
  /// Test seam: builds the provider for a URL.
  final ImageProvider Function(String url, int maxPx)? providerFor;
  /// Called once when every URL answered 404/410 (the picture was deleted).
  final VoidCallback? onRemoved;
  /// A GIF: loaded without the JPEG cleanup, which keeps one frame only.
  final bool animated;
  const PhotoFallback({super.key, required this.urls, this.placeholder, this.providerFor, this.onRemoved, this.animated = false});
  @override
  State<PhotoFallback> createState() => PhotoFallbackState();
}

class PhotoFallbackState extends State<PhotoFallback> {
  int i = 0;
  final failures = <String>[]; // "url → reason", newest last
  int _gen = 0; // bumps on retry so a fresh provider/key is used
  /// True once the current full-size URL has decoded.
  bool loaded = false;
  bool _toldRemoved = false;
  int _bytes = 0; // the decoded picture this page shows (logging only)

  @override
  void initState() {
    super.initState();
    Diag.viewerPages++;
  }
  String? _watchKey;
  ImageStream? _stream;
  ImageStreamListener? _listener;

  List<String> get urls => withRedditOriginals(widget.urls);

  @override
  void didUpdateWidget(PhotoFallback oldWidget) {
    super.didUpdateWidget(oldWidget);
    // The URL list changed (e.g. the media check resolved): start again from the best URL.
    if (oldWidget.urls.join('|') != widget.urls.join('|')) i = 0;
  }

  @override
  void dispose() {
    _unwatch();
    Diag.viewerPages--;
    Diag.viewerBytes -= _bytes;
    super.dispose();
  }

  void _unwatch() {
    if (_listener != null) _stream?.removeListener(_listener!);
    _stream = null;
    _listener = null;
    _watchKey = null;
  }

  /// Follows the current URL's load: marks [loaded] on the first frame, advances the chain on error.
  /// One listener per URL, so rebuilds can't report the same failure twice (the 1.3.5 bug).
  void _watch(ImageProvider p, String u, String key) {
    if (_watchKey == key) return;
    _unwatch();
    _watchKey = key;
    loaded = false;
    final s = p.resolve(createLocalImageConfiguration(context));
    final l = ImageStreamListener((info, sync) {
      final b = info.image.width * info.image.height * 4;
      Diag.viewerBytes += b - _bytes;
      _bytes = b;
      if (!mounted || _watchKey != key || loaded) return;
      if (sync) {
        loaded = true; // already decoded (prefetched): show it in this build
      } else {
        setState(() => loaded = true);
      }
    }, onError: (err, _) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_watchKey == key) _failed(u, err);
      });
    });
    _stream = s;
    _listener = l;
    s.addListener(l);
  }

  ImageProvider _provider(String u, int maxPx) => widget.providerFor?.call(u, maxPx) ?? viewerProvider(u, maxPx, animated: widget.animated);

  void _failed(String u, Object err) {
    final us = urls;
    if (!mounted || i >= us.length || us[i] != u) return; // stale or repeated report for an older URL
    setState(() {
      failures.add('$u → ${_reason(err)}');
      i++;
    });
    // Every URL answered 404/410: the picture was deleted (also when the thumbnail still shows).
    if (i >= us.length && !_toldRemoved && failures.every((f) => f.endsWith('HTTP 404') || f.endsWith('HTTP 410'))) {
      _toldRemoved = true;
      widget.onRemoved?.call();
    }
  }

  static String _reason(Object e) {
    final s = '$e';
    final m = RegExp(r'statusCode: (\d+)').firstMatch(s);
    if (m != null) return 'HTTP ${m.group(1)}';
    return s.length > 120 ? '${s.substring(0, 120)}…' : s;
  }

  void retry() {
    for (final u in urls) {
      PaintingBinding.instance.imageCache.evict(NetworkImage(u, headers: const {'User-Agent': viewerUserAgent}));
      PaintingBinding.instance.imageCache.clear();
    }
    PaintingBinding.instance.imageCache.clearLiveImages();
    _unwatch();
    setState(() {
      i = 0;
      failures.clear();
      _gen++;
      loaded = false;
    });
  }

  void _showDebug() {
    showModalBottomSheet(
      context: context,
      builder: (_) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: SelectableText(
            failures.isEmpty ? 'No load errors. Showing:\n${i < urls.length ? urls[i] : '-'}' : 'Load errors:\n${failures.join('\n')}',
            style: const TextStyle(fontSize: 12),
          ),
        ),
      ),
    );
  }

  Widget _errorView(List<String> us) {
    final removed = failures.isNotEmpty && failures.every((f) => f.endsWith('HTTP 404') || f.endsWith('HTTP 410'));
    return Center(
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        IconButton(icon: const Icon(Icons.refresh, color: Colors.white70), tooltip: 'Retry', onPressed: retry),
        const SizedBox(height: 4),
        Text(us.isEmpty ? 'No image URL for this post' : removed ? 'Removed' : 'Couldn\'t load image (${failures.isNotEmpty ? failures.last.split(' → ').last : 'error'})',
            style: const TextStyle(color: Colors.white54, fontSize: 12)),
        const Text('Long-press for details', style: TextStyle(color: Colors.white30, fontSize: 11)),
      ]),
    );
  }

  Widget _placeholder({Widget Function()? onError}) => Image(
        image: widget.placeholder!,
        fit: BoxFit.contain,
        gaplessPlayback: true,
        errorBuilder: (_, _, _) => onError?.call() ?? const SizedBox.shrink(),
      );

  @override
  Widget build(BuildContext context) {
    final us = urls;
    final ph = widget.placeholder;
    if (i >= us.length) {
      _unwatch();
      // Every full-size URL failed. With a thumbnail, stay on it quietly (small retry in the corner);
      // only show the error state when even that can't load.
      return GestureDetector(
        onLongPress: _showDebug,
        child: ph == null
            ? _errorView(us)
            : Stack(fit: StackFit.expand, children: [
                _placeholder(onError: () => _errorView(us)),
                Positioned(
                  right: 8,
                  bottom: 120,
                  child: IconButton(
                    key: const Key('quiet-retry'),
                    icon: const Icon(Icons.refresh, color: Colors.white54, size: 20),
                    tooltip: 'Retry full quality',
                    onPressed: retry,
                  ),
                ),
              ]),
      );
    }
    final u = us[i];
    final maxPx = viewerMaxPx(context);
    final p = _provider(u, maxPx);
    _watch(p, u, '$u#$_gen#$maxPx');
    return GestureDetector(
      onLongPress: _showDebug,
      child: Stack(fit: StackFit.expand, children: [
        // The thumbnail stays underneath; the full image fades in over it.
        if (ph != null) _placeholder(),
        AnimatedOpacity(
          key: const Key('full-fade'),
          opacity: loaded ? 1 : 0,
          duration: const Duration(milliseconds: 200),
          child: PhotoView(
            key: ValueKey('$u#$_gen'),
            imageProvider: p,
            minScale: PhotoViewComputedScale.contained,
            maxScale: PhotoViewComputedScale.covered * 4,
            strictScale: true, // a pinch can't go past the limits
            filterQuality: FilterQuality.medium, // smooth when zoomed in, instead of hard squares
            scaleStateChangedCallback: (s) => viewerZoomed.value = s != PhotoViewScaleState.initial,
            backgroundDecoration: const BoxDecoration(color: Colors.black),
            loadingBuilder: (_, _) => const SizedBox.shrink(),
            errorBuilder: (_, _, _) => const SizedBox.shrink(), // failures are handled by _watch
          ),
        ),
        if (!loaded)
          ph == null
              ? const Center(child: CircularProgressIndicator())
              // Full image still loading over the thumbnail: a small spinner in the top-right corner, under the
              // title bar, where it doesn't cover the picture.
              : Positioned(
                  top: MediaQuery.paddingOf(context).top + kToolbarHeight + 12,
                  right: 12,
                  child: Container(
                    key: const Key('full-loading'),
                    padding: const EdgeInsets.all(6),
                    decoration: const BoxDecoration(color: Colors.black45, shape: BoxShape.circle),
                    child: const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white70)),
                  ),
                ),
      ]),
    );
  }
}
