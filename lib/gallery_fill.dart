import 'dart:async';

import 'package:flutter/foundation.dart';

import 'archive.dart' show hobeesUserAgent;
import 'db.dart';
import 'models.dart';
import 'public_sources.dart' show Redlib, RedlibConfig;

/// Galleries that came in with only their first picture (Redlib and Reddit RSS listings carry no gallery
/// list): their pictures are read from the post's own Redlib page when the post is shown, then saved into every
/// copy of the post, so Following, subreddit and user pages all show the whole gallery after one read.
class GalleryFill {
  /// Reads at the same time.
  static const maxAtOnce = 2;

  /// A read that failed is tried again when the post is shown after this long.
  static Duration retryAfter = const Duration(minutes: 5);

  static final _queue = <Post>[];
  static final _busy = <String>{};
  static final _done = <String>{};
  static final _failedAt = <String, DateTime>{};
  static var _running = 0;

  /// The newest filled post (its id and the post with every picture), for open grids and viewers.
  static final filled = ValueNotifier<Post?>(null);

  /// Test seam: the gallery's pictures, read from the post page at [perm].
  @visibleForTesting
  static Future<List<String>> Function(String perm) read = (perm) => Redlib.galleryOf(perm, hobeesUserAgent);

  /// Whether [p] is a gallery that lists only its first picture.
  static bool needs(Post p) => p.raw['is_gallery'] == true && p.raw['media_metadata'] is! Map && p.id.isNotEmpty;

  /// Read [p]'s pictures if it needs them (it's being shown). [now]: the viewer, ahead of tiles.
  static void want(Post p, {bool now = false}) {
    if (!needs(p) || !RedlibConfig.enabled.value || _done.contains(p.id) || _busy.contains(p.id)) return;
    final f = _failedAt[p.id];
    if (f != null && DateTime.now().difference(f) < retryAfter) return;
    _busy.add(p.id);
    now ? _queue.add(p) : _queue.insert(0, p);
    _next();
  }

  static void _next() {
    while (_running < maxAtOnce && _queue.isNotEmpty) {
      final p = _queue.removeLast(); // the viewer, then the tiles shown last
      _running++;
      fill(p).whenComplete(() {
        _running--;
        _busy.remove(p.id);
        _next();
      }).ignore();
    }
  }

  /// Reads and saves [p]'s pictures; returns the post with all of them, or null.
  @visibleForTesting
  static Future<Post?> fill(Post p) async {
    try {
      final urls = await read('/r/${p.subreddit}/comments/${p.id}/');
      if (urls.length < 2) {
        // A gallery of one, or a page without its list: nothing more to show, and nothing to ask again.
        if (urls.isNotEmpty) _done.add(p.id);
        if (urls.isEmpty) _failedAt[p.id] = DateTime.now();
        return null;
      }
      final (data, meta) = galleryFields(urls);
      await Db.setPostGallery(p.id, data, meta);
      _done.add(p.id);
      _failedAt.remove(p.id);
      final q = Post.fromJson({...p.raw, 'is_gallery': true, 'gallery_data': data, 'media_metadata': meta});
      if (q != null) filled.value = q;
      return q;
    } catch (_) {
      _failedAt[p.id] = DateTime.now();
      return null;
    }
  }

  /// Reddit's gallery fields for [urls] (i.redd.it pictures, or the same through your instance's /img/).
  static (Map<String, dynamic>, Map<String, dynamic>) galleryFields(List<String> urls) {
    final items = <Map<String, dynamic>>[];
    final meta = <String, dynamic>{};
    for (final (i, u) in urls.indexed) {
      final file = Uri.tryParse(u)?.pathSegments.lastOrNull ?? '';
      final dot = file.lastIndexOf('.');
      final ext = dot < 0 ? '' : file.substring(dot + 1).toLowerCase();
      var id = dot < 0 ? file : file.substring(0, dot);
      if (id.isEmpty || meta.containsKey(id)) id = 'g$i';
      items.add({'media_id': id});
      meta[id] = {
        'status': 'valid',
        'e': ext == 'gif' ? 'AnimatedImage' : 'Image',
        // Only for i.redd.it pictures: the original's address is built from it. Through your instance, the
        // address given is used as it is.
        if (u.startsWith('https://i.redd.it/')) 'm': 'image/${ext == 'jpg' ? 'jpeg' : ext}',
        's': ext == 'gif' ? {'gif': u} : {'u': u},
      };
    }
    return ({'items': items}, meta);
  }

  @visibleForTesting
  static void debugReset() {
    _queue.clear();
    _busy.clear();
    _done.clear();
    _failedAt.clear();
    _running = 0;
    filled.value = null;
  }
}
