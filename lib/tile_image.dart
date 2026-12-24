import 'package:flutter/material.dart';
import 'archive.dart' show isGoneError, isRefusedError;
import 'gallery_reveal.dart';
import 'models.dart';
import 'perf_log.dart' show Diag;
import 'video_poster.dart';

/// Addresses a grid tile can show for [m], in order: the small preview, Reddit's resized copy, and for pictures
/// the original (decoded at tile size). A video's backup copy is a video file, so it isn't tried as a picture. The viewer tries the same ones, so a tile no longer stays broken when
/// the picture itself opens fine.
List<String> tileUrls(MediaItem m) => {
      if (m.thumb.isNotEmpty) m.thumb,
      if (m.type == MediaType.image && (m.preview ?? '').isNotEmpty) m.preview!,
      if (m.type == MediaType.image && m.url.startsWith('http')) m.url,
    }.toList();

/// A grid tile's picture: tries each of [urls] in turn. [onGone] runs once if every one answered 404/410
/// (deleted), not when some just failed to load (offline, slow, blocked).
class TileImage extends StatefulWidget {
  /// Test seam: the picture for one address. [reveal]: the tile is part of a gallery that shows together.
  static Widget Function(String url, int cacheWidth, String? label, ImageErrorWidgetBuilder onError, TileReveal? reveal) image =
      _network;

  static Widget _network(String u, int cacheWidth, String? label, ImageErrorWidgetBuilder onError, TileReveal? reveal) =>
      Image.network(
        u,
        key: ValueKey(u),
        fit: BoxFit.cover,
        cacheWidth: cacheWidth,
        gaplessPlayback: true,
        semanticLabel: label,
        frameBuilder: (_, child, frame, sync) {
          // A picture already in memory shows at once, as before.
          if (sync) {
            reveal?.ready();
            return child;
          }
          if (frame != null) reveal?.ready();
          const fade = Duration(milliseconds: 180);
          if (reveal == null) return AnimatedOpacity(opacity: frame == null ? 0 : 1, duration: fade, child: child);
          return ValueListenableBuilder<bool>(
            valueListenable: reveal.shown,
            builder: (_, all, _) => AnimatedOpacity(opacity: frame != null && all ? 1 : 0, duration: fade, child: child),
          );
        },
        errorBuilder: onError,
      );

  final List<String> urls;
  final int cacheWidth;
  final String? label;
  final VoidCallback? onGone;
  /// For a video tile: when there's no picture or none loads, show a frame from the video instead.
  final MediaItem? video;
  /// Runs once if every address answered refused or deleted (401/403/404/410).
  final VoidCallback? onRefused;
  /// For [video]: no frame could be made and every link of the video answered refused / deleted (the code).
  final void Function(int code)? onDead;
  /// The post id when this tile is one of a gallery's: its pictures show together (see [GalleryReveal]).
  final String? together;
  const TileImage(
      {super.key, required this.urls, this.cacheWidth = 360, this.label, this.onGone, this.video, this.onRefused, this.onDead, this.together});
  @override
  State<TileImage> createState() => _TileImageState();
}

class _TileImageState extends State<TileImage> {
  int i = 0;
  bool allGone = true, allRefused = true;
  TileReveal? _reveal;

  @override
  void initState() {
    super.initState();
    Diag.tiles++;
    _join();
  }

  void _join() {
    final id = widget.together;
    _reveal = id == null ? null : GalleryReveal.join(id);
  }

  @override
  void dispose() {
    Diag.tiles--;
    _reveal?.leave();
    super.dispose();
  }

  @override
  void didUpdateWidget(TileImage old) {
    super.didUpdateWidget(old);
    final urls = old.urls.join('|') != widget.urls.join('|');
    if (urls) {
      i = 0;
      allGone = true;
      allRefused = true;
    }
    if (urls || old.together != widget.together) {
      _reveal?.leave();
      _join();
    }
  }

  void _failed(Object err) {
    if (!isGoneError(err)) allGone = false;
    if (!isRefusedError(err)) allRefused = false;
    final next = i + 1;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (next < widget.urls.length) {
        setState(() => i = next);
      } else {
        setState(() => i = widget.urls.length);
        if (allGone) widget.onGone?.call();
        if (allRefused) widget.onRefused?.call();
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    Widget broken() => Container(color: cs.surfaceContainerHighest, child: const Icon(Icons.broken_image));
    final v = widget.video;
    // No picture of its own will load: it doesn't hold the rest of its gallery back.
    if (widget.urls.isEmpty || i >= widget.urls.length) _reveal?.ready();
    if (v != null && (widget.urls.isEmpty || i >= widget.urls.length)) return VideoPosterImage(item: v, cacheWidth: widget.cacheWidth, onDead: widget.onDead);
    if (widget.urls.isEmpty) return Container(color: cs.surfaceContainerHighest, child: const Icon(Icons.movie));
    if (i >= widget.urls.length) return broken();
    final u = widget.urls[i];
    return TileImage.image(u, widget.cacheWidth, widget.label, (_, err, _) {
      _failed(err);
      return Container(color: cs.surfaceContainerHighest);
    }, _reveal);
  }
}
