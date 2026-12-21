import 'dart:async';

import 'package:flutter/widgets.dart';

import 'archive_ui.dart' show imageHeaders;
import 'db.dart';
import 'models.dart';

/// Picture sizes measured from their loaded tile pictures, for posts that came without one (Redlib gives none
/// for i.redd.it pictures, so their tiles were square). The grid shapes those tiles with them, and each is saved
/// into the post, so a picture is measured once.
class MediaSizes {
  static final _aspect = <String, double>{};
  static final _asked = <String>{};
  static final _queue = <(Post, MediaItem)>[];
  static var _running = 0;

  /// Pictures measured at the same time.
  static const maxAtOnce = 4;

  /// Bumped (at most every 400 ms) when sizes come in, so the grid lays its tiles out again.
  static final version = ValueNotifier<int>(0);
  static Timer? _bump;

  /// The measured width / height of [m]'s picture, or null.
  static double? aspect(MediaItem m) => _aspect[m.thumb];

  /// Measure [m]'s picture if nothing knows its shape yet (the tile is being shown).
  static void want(Post p, MediaItem m) {
    if (m.aspect != null || m.type != MediaType.image || m.thumb.isEmpty || !_asked.add(m.thumb)) return;
    _queue.add((p, m));
    _next();
  }

  static void _next() {
    while (_running < maxAtOnce && _queue.isNotEmpty) {
      final (p, m) = _queue.removeLast(); // the newest wants first: the tiles on screen now
      _running++;
      measure(m.thumb).then((s) async {
        if (s != null) await found(p, m, s.$1, s.$2);
      }).catchError((_) {}).whenComplete(() {
        _running--;
        _next();
      });
    }
  }

  /// The size of the picture at [url], decoded at tile size (the same cache entry the tile uses, so it isn't
  /// downloaded twice). Null when it doesn't load. Test seam.
  @visibleForTesting
  static Future<(int, int)?> Function(String url) measure = (url) {
    final c = Completer<(int, int)?>();
    final stream = ResizeImage.resizeIfNeeded(360, null, NetworkImage(url, headers: imageHeaders)).resolve(ImageConfiguration.empty);
    late final ImageStreamListener l;
    l = ImageStreamListener((info, _) {
      if (!c.isCompleted) c.complete((info.image.width, info.image.height));
      info.dispose();
      stream.removeListener(l);
    }, onError: (_, _) {
      if (!c.isCompleted) c.complete(null);
      stream.removeListener(l);
    });
    stream.addListener(l);
    return c.future.timeout(const Duration(seconds: 30), onTimeout: () {
      stream.removeListener(l);
      return null;
    });
  };

  /// [m]'s picture is [w] x [h]: shape its tile, and save the size into the post.
  static Future<void> found(Post p, MediaItem m, int w, int h) async {
    if (w <= 0 || h <= 0) return;
    _aspect[m.thumb] = w / h;
    if (p.media.length == 1) {
      // Saved together every few seconds rather than one write per picture.
      _unsaved[p.id] = (w, h);
      _save ??= Timer(saveEvery, flush);
    }
    _bump ??= Timer(const Duration(milliseconds: 400), () {
      _bump = null;
      version.value++;
    });
  }

  static final _unsaved = <String, (int, int)>{};
  static Timer? _save;
  @visibleForTesting
  static Duration saveEvery = const Duration(seconds: 3);

  /// Saves the sizes measured since the last save.
  static Future<void> flush() async {
    _save?.cancel();
    _save = null;
    if (_unsaved.isEmpty) return;
    final batch = Map.of(_unsaved);
    _unsaved.clear();
    try {
      await Db.setPostSizes(batch);
    } catch (_) {}
  }

  @visibleForTesting
  static void debugReset() {
    _unsaved.clear();
    _save?.cancel();
    _save = null;
    _aspect.clear();
    _asked.clear();
    _queue.clear();
    _running = 0;
    _bump?.cancel();
    _bump = null;
  }
}
