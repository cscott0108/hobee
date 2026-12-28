import 'dart:async';
import 'dart:math' show max;
import 'dart:typed_data' show BytesBuilder;
import 'dart:ui' as ui;
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:image/image.dart' as img;
import 'package:path_provider/path_provider.dart';
import 'dart:io';
import 'app_active.dart';
import 'crash_log.dart';
import 'db.dart';
import 'embeds.dart';
import 'models.dart';

/// Duplicate collapsing for reposts / crossposts of the same image or gallery.
///
/// 1. Exact keys: crosspost_parent, i.redd.it / i.imgur filename, gallery media_id set, preview source path,
///    video file ids (v.redd.it, RedGIFs, Imgur gifv/mp4).
/// 2. Perceptual: 64-bit dHash of a small thumbnail (algorithm as in JohannesBuchner/imagehash `dhash`),
///    computed in an isolate, cached in SQLite, grouped at Hamming distance <= [maxDistance].
///    Galleries match when most of their hashed images match.
/// Settings → 'Compare video frames' (off by default): grab 4 frames of videos on screen and match
/// re-uploads by their content. Costs data and time, so it runs one video at a time.
final videoFrameHashing = ValueNotifier<bool>(false);

class VideoFrames {
  final double seconds;
  final List<int> hashes; // one per [Dedupe.frameSpots]
  const VideoFrames(this.seconds, this.hashes);
}

class Dedupe {
  static const maxDistance = 6;
  /// Single videos of the same length (within [videoSeconds]) match at this looser thumbnail distance.
  static const videoDistance = 12;
  static const videoSeconds = 1.0;

  /// Frame spots (percent of the length) for [videoFrameHashing], and how close each frame must be.
  static const frameSpots = [10, 40, 70, 90];
  static const frameDistance = 10;
  static final Map<String, VideoFrames?> _frames = {}; // video url -> frames (null = failed)
  static final Set<String> _framePending = {};
  static final List<String> _frameQueue = [];
  static bool _frameRunning = false;
  /// Videos whose frames were read / could not be read this session (shown under the setting).
  static final frameStats = ValueNotifier<(int, int)>((0, 0));
  static int _frameErrorsLogged = 0;

  /// Grabs and hashes the frames of a video file. Test seam; the app uses Android's MediaMetadataRetriever.
  static Future<VideoFrames?> Function(String url) grabFrames = _nativeFrames;

  @visibleForTesting
  static void debugSetFrames(String url, VideoFrames? f) => _frames[url] = f;

  /// Playable file for frame grabbing: Reddit's own mp4 or an Imgur mp4. RedGIFs/Streamable need
  /// resolving first and are skipped.
  static String? frameUrl(Post p) {
    if (!isSingleVideo(p)) return null;
    final m = p.media.first;
    if (m.redditVideo && m.url.contains('v.redd.it/')) return m.url;
    if (RegExp(r'^https://i\.imgur\.com/[A-Za-z0-9]+\.mp4$').hasMatch(m.url)) return m.url;
    return null;
  }

  /// Ask for this video's frames (called for tiles on screen, so only videos in view cost data).
  /// One video at a time, newest request first. Results bump [version] so the grid regroups.
  static void wantFrames(Post p) {
    if (!videoFrameHashing.value) return;
    final u = frameUrl(p);
    if (u == null || _frames.containsKey(u) || !_framePending.add(u)) return;
    _frameQueue.add(u);
    _pumpFrames();
  }

  static void _pumpFrames() {
    if (_frameRunning || _frameQueue.isEmpty) return;
    _frameRunning = true;
    final u = _frameQueue.removeLast();
    _loadFrames(u).then((f) => _frames[u] = f, onError: (Object e, StackTrace s) {
      _frames[u] = null;
      // Keep the first few reasons in the crash log (Settings → Crash log) so failures can be diagnosed.
      if (_frameErrorsLogged++ < 3) CrashLog.record('Video frames failed for $u: $e', s, 'frames');
      return null;
    }).then((f) {
      final (ok, bad) = frameStats.value;
      frameStats.value = f == null ? (ok, bad + 1) : (ok + 1, bad);
    }).whenComplete(() {
      _frameRunning = false;
      _framePending.remove(u);
      _bump ??= Timer(const Duration(milliseconds: 2000), () {
        _bump = null;
        version.value++;
      });
      _pumpFrames();
    });
  }

  static List<String> _frameKeys(String u) => ['$u#d', for (final t in frameSpots) '$u#t$t'];

  /// Cached in the phash table: `url#d` = length in ms (0 = failed), `url#t10` … = frame hashes.
  static Future<VideoFrames?> _loadFrames(String u) async {
    final keys = _frameKeys(u);
    final got = await Db.hashes(keys);
    if (got.length == keys.length) return _fromCache(got, keys);
    final f = await grabFrames(u);
    await Db.setHash(keys[0], f == null ? 0 : (f.seconds * 1000).round());
    if (f != null) {
      for (var k = 0; k < frameSpots.length; k++) {
        await Db.setHash(keys[k + 1], f.hashes[k]);
      }
    }
    return f;
  }

  static VideoFrames? _fromCache(Map<String, int?> got, List<String> keys) {
    final ms = got[keys[0]] ?? 0;
    final hs = [for (final k in keys.skip(1)) got[k]];
    if (ms <= 0 || hs.any((h) => h == null)) return null;
    return VideoFrames(ms / 1000, hs.cast<int>());
  }

  static const _media = MethodChannel('hobee/media');

  static const _ua = 'android:io.github.cscott0108.hobees:v1.3.7 (personal gallery app)';
  static const maxFrameFileBytes = 8 << 20;

  /// Smallest copy worth trying first: Reddit serves 220p versions (well under 1 MB for a short clip).
  static List<String> frameSources(String url) {
    final m = RegExp(r'^(https://v\.redd\.it/[A-Za-z0-9]+)/').firstMatch(url);
    if (m == null) return [url];
    return ['${m.group(1)}/CMAF_220.mp4', '${m.group(1)}/DASH_220.mp4', url];
  }

  /// Downloads a small copy (streaming a remote file through the retriever can stall), reads the frames
  /// from the local file, then deletes it.
  static Future<VideoFrames?> _nativeFrames(String url) async {
    File? f;
    Object? last;
    for (final src in frameSources(url)) {
      try {
        final bytes = await fetchCapped(src, maxFrameFileBytes, timeout: const Duration(seconds: 20));
        if (bytes == null) {
          last = 'not found or over ${maxFrameFileBytes >> 20} MB: $src';
          continue;
        }
        f = File('${(await getTemporaryDirectory()).path}/frames_${src.hashCode.toUnsigned(32)}.mp4');
        await f.writeAsBytes(bytes, flush: true);
        break;
      } catch (e) {
        last = e;
      }
    }
    if (f == null) throw StateError('no downloadable copy ($last)');
    final Map<String, dynamic>? r;
    try {
      r = await _media.invokeMapMethod<String, dynamic>('frames', {'path': f.path, 'spots': frameSpots}).timeout(const Duration(seconds: 30));
    } finally {
      try {
        await f.delete();
      } catch (_) {}
    }
    final ms = (r?['durationMs'] as num?)?.toInt() ?? 0;
    final frames = (r?['frames'] as List?) ?? const [];
    if (ms <= 0 || frames.length != frameSpots.length) throw StateError('no video length or frames (durationMs=$ms, frames=${frames.length})');
    final hs = <int>[];
    for (var k = 0; k < frames.length; k++) {
      final b = frames[k];
      final h = b is Uint8List && b.isNotEmpty ? await hashBytes(b) : null;
      if (h == null) throw StateError('frame at ${frameSpots[k]}% unreadable (${b is Uint8List ? b.length : 0} bytes)');
      hs.add(h);
    }
    return VideoFrames(ms / 1000, hs);
  }

  /// One video (or animated) item; compared only with other single videos.
  static bool isSingleVideo(Post p) => p.media.length == 1 && p.media.first.type != MediaType.image;

  /// Test seam: put a known thumbnail hash in the memory cache.
  @visibleForTesting
  static void debugSetHash(String url, int? hash) => _mem[url] = hash;
  static const _maxPerPost = 4; // hash at most this many images per gallery
  static const _bands = maxDistance + 1; // 7 bands of 9 bits (last one 10)
  static const _bandBits = 9;
  static const _bandMask = (1 << 10) - 1; // last band: bits 54..63
  static const _bandMask9 = (1 << 9) - 1;
  static final Map<String, int?> _mem = {}; // thumb url -> hash (null = failed)
  static final Map<String, List<String>> _keys = {}; // post id -> exact keys (posts don't change)
  static final Set<String> _pending = {};
  static final version = ValueNotifier<int>(0); // bumps when new hashes arrive
  static Timer? _bump;
  static int _running = 0;
  static final List<String> _queue = [];

  /// For the perf samples: picture hashes running and waiting, video frame reads running and waiting.
  static (int, int, int, int) get work => (_running, _queue.length, _frameRunning ? 1 : 0, _frameQueue.length);

  /// Groups [posts] (already ordered); returns representatives in order and a map rep.id -> all copies (incl. rep).
  static (List<Post>, Map<String, List<Post>>) collapse(List<Post> posts) {
    final n = posts.length;
    final parent = List<int>.generate(n, (i) => i);
    int find(int x) {
      while (parent[x] != x) {
        parent[x] = parent[parent[x]];
        x = parent[x];
      }
      return x;
    }

    void union(int a, int b) {
      final ra = find(a), rb = find(b);
      if (ra != rb) parent[rb < ra ? ra : rb] = rb < ra ? rb : ra; // keep the earliest index as root
    }

    // 1) exact keys
    final seen = <String, int>{};
    for (var i = 0; i < n; i++) {
      for (final k in _keys.putIfAbsent(posts[i].id, () => exactKeys(posts[i]).toList())) {
        final j = seen[k];
        if (j == null) {
          seen[k] = i;
        } else {
          union(i, j);
        }
      }
    }

    // 2) perceptual hashes (whatever is cached so far; missing ones are queued)
    final hashes = List<List<int>>.generate(n, (i) {
      final out = <int>[];
      for (final m in posts[i].media.take(_maxPerPost)) {
        if (m.thumb.isEmpty) continue;
        final h = _mem[m.thumb];
        if (h != null) {
          out.add(h);
        } else if (!_mem.containsKey(m.thumb)) {
          _enqueue(m.thumb);
        }
      }
      return out;
    });
    // Candidate pairs via band buckets instead of all-pairs: a 64-bit hash split into
    // maxDistance + 1 bands; two hashes within maxDistance bits must agree exactly on at least
    // one band (pigeonhole), so only posts sharing a band bucket are compared. Same result,
    // roughly linear instead of quadratic on big profiles.
    final video = [for (final p in posts) isSingleVideo(p)];
    final dur = [for (var i = 0; i < n; i++) video[i] ? posts[i].media.first.duration : null];
    final buckets = <int, List<int>>{};
    for (var i = 0; i < n; i++) {
      final hs = hashes[i];
      if (hs.isEmpty) continue;
      if (video[i] && dur[i] != null) continue; // compared by duration below
      // Kinds never match each other: single picture 0, gallery 1, single video 2.
      final kind = video[i] ? 2 : (hs.length == 1 ? 0 : 1);
      for (final h in hs) {
        for (var b = 0; b < _bands; b++) {
          final key = (((h >> (b * _bandBits)) & (b == _bands - 1 ? _bandMask : _bandMask9)) << 8) | (b << 2) | kind;
          (buckets[key] ??= <int>[]).add(i);
        }
      }
    }
    final tried = <int>{};
    for (final list in buckets.values) {
      if (list.length < 2) continue;
      for (var a = 0; a < list.length; a++) {
        for (var b = a + 1; b < list.length; b++) {
          final i = list[a], j = list[b];
          if (i == j || find(i) == find(j)) continue;
          final pair = i < j ? i * n + j : j * n + i;
          if (!tried.add(pair)) continue;
          if (_similar(hashes[i], hashes[j])) union(i, j);
        }
      }
    }

    // 3) single videos with a known duration: re-uploads get a different poster frame, so the thumbnail
    //    may differ more than a picture's would. Same length (±[videoSeconds]) + loose distance ([videoDistance]).
    _byLength(dur, (i, j) => find(i) == find(j), (i, j) {
      if (hashes[i].isNotEmpty && hashes[j].isNotEmpty && hamming(hashes[i][0], hashes[j][0]) <= videoDistance) union(i, j);
    });

    // 4) optional (Settings → Compare video frames): frames at 10/40/70/90 % of videos seen so far.
    //    Same length (from the file itself) and most frames alike → same video, whatever the poster frame.
    if (videoFrameHashing.value) {
      final fr = [for (var i = 0; i < n; i++) video[i] ? _frames[frameUrl(posts[i]) ?? ''] : null];
      _byLength([for (final f in fr) f?.seconds], (i, j) => find(i) == find(j), (i, j) {
        if (framesMatch(fr[i]!.hashes, fr[j]!.hashes)) union(i, j);
      });
    }

    final groups = <int, List<Post>>{};
    for (var i = 0; i < n; i++) {
      groups.putIfAbsent(find(i), () => []).add(posts[i]);
    }
    final reps = <Post>[];
    final copies = <String, List<Post>>{};
    for (var i = 0; i < n; i++) {
      if (find(i) != i) continue;
      final g = groups[i]!;
      // Show the best copy (Live > Archive > Removed, then biggest image) at the slot of the earliest one.
      final best = g.length == 1 ? g.first : g.reduce((a, b) => quality(b) > quality(a) ? b : a);
      reps.add(best);
      if (g.length > 1) copies[best.id] = [best, ...g.where((p) => !identical(p, best))];
    }
    return (reps, copies);
  }

  /// Higher is better: live beats archived beats removed, then resolution of the preview source.
  static int quality(Post p) {
    final r = p.raw;
    final removed = r['removed_by_category'] != null || r['author'] == '[deleted]' || r['selftext'] == '[removed]' || r['selftext'] == '[deleted]';
    final tier = r['_hobee_live'] == true ? 2 : (removed ? 0 : 1);
    var px = 0;
    try {
      final s = r['preview']['images'][0]['source'];
      px = ((s['width'] as num) * (s['height'] as num)).toInt();
    } catch (_) {}
    return tier * 1000000000 + px.clamp(0, 999999999);
  }

  static bool _similar(List<int> a, List<int> b) {
    if (a.length == 1) return hamming(a[0], b[0]) <= maxDistance;
    var hit = 0;
    for (final x in a) {
      if (b.any((y) => hamming(x, y) <= maxDistance)) hit++;
    }
    final need = ((a.length < b.length ? a.length : b.length) * 0.6).ceil();
    return hit >= need;
  }

  /// Calls [match] for every pair whose lengths are within [videoSeconds] (null lengths are skipped).
  /// Bucketed by rounded seconds; lengths within 1 s are at most one bucket apart, so this is near linear.
  static void _byLength(List<double?> secs, bool Function(int, int) same, void Function(int, int) match) {
    final by = <int, List<int>>{};
    for (var i = 0; i < secs.length; i++) {
      if (secs[i] != null) (by[secs[i]!.round()] ??= <int>[]).add(i);
    }
    for (final MapEntry(key: s, value: list) in by.entries) {
      final next = by[s + 1] ?? const <int>[];
      for (var a = 0; a < list.length; a++) {
        final i = list[a];
        for (final j in [...list.skip(a + 1), ...next]) {
          if (same(i, j) || (secs[i]! - secs[j]!).abs() > videoSeconds) continue;
          match(i, j);
        }
      }
    }
  }

  /// Frame hashes taken at the same spots: a match when at least 3 of 4 spots are within [frameDistance].
  static bool framesMatch(List<int> a, List<int> b) {
    if (a.isEmpty || a.length != b.length) return false;
    var hit = 0;
    for (var k = 0; k < a.length; k++) {
      if (hamming(a[k], b[k]) <= frameDistance) hit++;
    }
    return hit * 4 >= a.length * 3;
  }

  static int hamming(int a, int b) {
    var x = a ^ b, c = 0;
    while (x != 0) {
      x &= x - 1;
      c++;
    }
    return c;
  }

  static final _file = RegExp(r'(?:i\.redd\.it|i\.imgur\.com|preview\.redd\.it|external-preview\.redd\.it)/([A-Za-z0-9_-]+)');

  static final _vReddit = RegExp(r'v\.redd\.it/([A-Za-z0-9]+)');
  static final _imgurVideo = RegExp(r'imgur\.com/([A-Za-z0-9]{5,8})\.(?:gifv|mp4)(?:[?#]|$)', caseSensitive: false);

  /// Video file ids of a single-media post: v.redd.it id, RedGIFs id, Imgur .gifv/.mp4 id (all hosts).
  /// Looks at the media item, the post URL, and reddit_video fallback/HLS/DASH urls (own and crosspost parent).
  static Iterable<String> videoKeys(Post p) sync* {
    final r = p.raw;
    final m = p.media.first;
    final urls = <String>{m.url, ?m.hls, '${r['url'] ?? ''}', '${r['url_overridden_by_dest'] ?? ''}'};
    final cp = r['crosspost_parent_list'];
    for (final d in [r, if (cp is List && cp.isNotEmpty && cp.first is Map) cp.first as Map]) {
      for (final k in ['secure_media', 'media']) {
        final rv = d[k] is Map ? (d[k] as Map)['reddit_video'] : null;
        if (rv is Map) {
          for (final f in ['fallback_url', 'hls_url', 'dash_url']) {
            if (rv[f] is String) urls.add(rv[f] as String);
          }
        }
      }
    }
    final out = <String>{};
    for (final u in urls) {
      if (u.isEmpty) continue;
      final v = _vReddit.firstMatch(u);
      if (v != null) out.add('v:vr:${v.group(1)}');
      final rg = Embeds.redgifsId(u);
      if (rg != null) out.add('v:rg:$rg');
      final im = _imgurVideo.firstMatch(u);
      if (im != null) out.add('v:im:${im.group(1)}');
    }
    yield* out;
  }

  static Iterable<String> exactKeys(Post p) sync* {
    final r = p.raw;
    final cp = r['crosspost_parent'];
    if (cp is String && cp.isNotEmpty) yield 'cp:${cp.replaceFirst('t3_', '')}';
    yield 'id:${p.id}'; // same post from Live + Arctic Shift + PullPush
    yield 'cp:${p.id}'; // the original of a crosspost collapses with its crossposts
    final meta = r['media_metadata'];
    if (meta is Map && meta.isNotEmpty) {
      final ids = meta.keys.map((k) => '$k').toList()..sort();
      yield 'gal:${ids.join(',')}';
      return;
    }
    if (p.media.length == 1) {
      yield* videoKeys(p);
      for (final u in [p.media.first.url, '${r['url'] ?? ''}']) {
        final m = _file.firstMatch(originalOf(u));
        if (m != null) yield 'f:${m.group(1)}';
      }
      try {
        final src = '${r['preview']['images'][0]['source']['url']}';
        final m = _file.firstMatch(originalOf(src));
        if (m != null) yield 'f:${m.group(1)}';
      } catch (_) {}
    }
  }

  // ---- hashing ----

  /// Loads cached hashes for these thumbs from SQLite (call before [collapse]).
  static Future<void> warm(List<Post> posts) async {
    final urls = <String>{
      for (final p in posts)
        for (final m in p.media.take(_maxPerPost))
          if (m.thumb.isNotEmpty && !_mem.containsKey(m.thumb)) m.thumb
    };
    if (urls.isNotEmpty) _mem.addAll(await Db.hashes(urls.toList()));
    if (!videoFrameHashing.value) return;
    final vids = {for (final p in posts) ?frameUrl(p)}..removeWhere(_frames.containsKey);
    if (vids.isEmpty) return;
    final got = await Db.hashes([for (final u in vids) ..._frameKeys(u)]);
    for (final u in vids) {
      final keys = _frameKeys(u);
      if (keys.every(got.containsKey)) _frames[u] = _fromCache(got, keys);
    }
  }

  /// Another page opened: the pictures still waiting for a hash are dropped (the ones being hashed finish). The new
  /// page queues its own; saved hashes stay. The queue used to grow across pages to thousands, and working
  /// through it regrouped the whole feed every 2 s, keeping a core or two busy long after you'd moved on.
  static void dropQueued() {
    _pending.removeAll(_queue);
    _queue.clear();
    _resume?.cancel();
    _resume = null;
  }

  /// The grid is moving: no new picture is hashed until it has been still for [settle]. A page with a thousand new
  /// pictures kept one or two cores busy for minutes, and scrolling it stuttered.
  static void scrolled() => _scrolledAt = DateTime.now();
  @visibleForTesting
  static Duration settle = const Duration(milliseconds: 600);
  static DateTime? _scrolledAt;
  static Timer? _resume;

  static void _enqueue(String url) {
    if (_pending.add(url)) {
      _queue.add(url);
      _pump();
    }
  }

  /// How often new hashes regroup the grid while [waiting] pictures are still queued. Each regroup redraws the
  /// whole feed: a big page used to do that every 2 s for minutes, and scrolling stuttered.
  static Duration regroupEvery(int waiting) => Duration(seconds: waiting > 100 ? 8 : 2);

  static void _pump() {
    final at = _scrolledAt;
    if (at != null && _queue.isNotEmpty) {
      final left = settle - DateTime.now().difference(at);
      if (left > Duration.zero) {
        _resume ??= Timer(left, () {
          _resume = null;
          _pump();
        });
        return;
      }
    }
    while (_running < 2 && _queue.isNotEmpty) { // 2 at a time: scrolling stays smooth while a big queue drains
      final u = _queue.removeAt(0);
      _running++;
      AppActive.wait().then((_) => _hashUrl(u)).then((h) async { // nothing new is hashed in the background
        _mem[u] = h;
        await Db.setHash(u, h);
      }).whenComplete(() {
        _running--;
        _pending.remove(u);
        if (_queue.isEmpty && _running == 0) {
          // The last one: regroup now.
          _bump?.cancel();
          _bump = null;
          version.value++;
        } else {
          _bump ??= Timer(regroupEvery(_queue.length), () {
            _bump = null;
            version.value++;
          });
        }
        _pump();
      });
    }
  }

  /// Cached hash for a thumb (memory, then SQLite); [fetch] downloads and hashes when missing.
  static Future<int?> hashFor(String url, {bool fetch = true}) async {
    if (url.isEmpty) return null;
    if (_mem.containsKey(url)) return _mem[url];
    final got = await Db.hashes([url]);
    if (got.containsKey(url)) return _mem[url] = got[url];
    if (!fetch) return null;
    final h = await _hashUrl(url);
    _mem[url] = h;
    await Db.setHash(url, h);
    return h;
  }

  static int? cachedHash(String url) => _mem[url];
  static bool known(String url) => _mem.containsKey(url);
  static const maxPerPost = _maxPerPost;
  static const maxHashBytes = 2 << 20;

  /// Test seam: the HTTP client for [fetchCapped].
  static http.Client Function() client = http.Client.new;

  /// Downloads [url] into memory, giving up (null) as soon as it turns out bigger than [cap] bytes, from its
  /// stated size or while reading. Deep Search posts often have no thumbnail, so the address is the original
  /// (a full size photo, a long GIF, a video): reading those whole just to skip them took gigabytes.
  static Future<Uint8List?> fetchCapped(String url, int cap, {Duration timeout = const Duration(seconds: 15)}) async {
    final cl = client();
    try {
      final rq = http.Request('GET', Uri.parse(url))..headers['User-Agent'] = _ua;
      final s = await cl.send(rq).timeout(timeout);
      if (s.statusCode != 200 || (s.contentLength ?? 0) > cap) return null;
      final b = BytesBuilder(copy: false);
      await for (final chunk in s.stream.timeout(timeout)) {
        b.add(chunk);
        if (b.length > cap) return null; // leaving the loop stops the download
      }
      return b.isEmpty ? null : b.takeBytes();
    } finally {
      cl.close();
    }
  }

  /// Video and stream addresses can't be hashed as pictures.
  static bool hashable(String url) =>
      !RegExp(r'\.(mp4|webm|mov|m3u8|mpd)(\?|$)', caseSensitive: false).hasMatch(Uri.tryParse(url)?.path ?? url);

  static Future<int?> _hashUrl(String url) async {
    if (!hashable(url)) return null;
    try {
      // Big files (full size photos, long GIFs) would need a lot of memory to decode; they are skipped.
      final bytes = await fetchCapped(url, maxHashBytes);
      if (bytes == null) return null;
      return await hashBytes(bytes);
    } catch (_) {
      return null;
    }
  }
}

/// Width pictures are decoded at for hashing: 16 px per hash column, close enough to the old full-size average
/// (about 60 KB of pixels instead of tens of MB).
const hashDecodeWidth = 144;

/// Test seam: decodes [bytes] at [width] px wide (Android's own decoder; a JPEG decodes straight to that size).
Future<ui.Codec> Function(Uint8List bytes, int width) hashDecoder =
    (b, w) => ui.instantiateImageCodec(b, targetWidth: w);

/// [dHash] of a picture decoded small by the engine. The old way decoded the whole picture in Dart, in an
/// isolate that shares the app's memory: hundreds of those took gigabytes and paused the screen. Gives the same
/// hash as [dHash] within a bit or two, so saved hashes stay valid.
Future<int?> hashBytes(Uint8List bytes) async {
  ui.Codec? codec;
  ui.Image? im;
  try {
    codec = await hashDecoder(bytes, hashDecodeWidth);
    im = (await codec.getNextFrame()).image;
    final data = await im.toByteData(format: ui.ImageByteFormat.rawStraightRgba);
    return data == null ? null : dHashRgba(data.buffer.asUint8List(), im.width, im.height);
  } catch (_) {
    return null;
  } finally {
    im?.dispose();
    codec?.dispose();
  }
}

/// [dHash] of raw RGBA pixels: grayscale, average down to 9x8, bit = left cell brighter than right.
int? dHashRgba(Uint8List px, int w, int h) {
  if (w < 1 || h < 1 || px.length < w * h * 4) return null;
  final g = List<double>.filled(9 * 8, 0);
  for (var cy = 0; cy < 8; cy++) {
    final y0 = cy * h ~/ 8, y1 = max(y0 + 1, (cy + 1) * h ~/ 8);
    for (var cx = 0; cx < 9; cx++) {
      final x0 = cx * w ~/ 9, x1 = max(x0 + 1, (cx + 1) * w ~/ 9);
      var s = 0.0;
      for (var y = y0; y < y1; y++) {
        for (var x = x0; x < x1; x++) {
          final i = (y * w + x) * 4;
          s += 0.299 * px[i] + 0.587 * px[i + 1] + 0.114 * px[i + 2];
        }
      }
      g[cy * 9 + cx] = s / ((y1 - y0) * (x1 - x0));
    }
  }
  var hash = 0;
  for (var y = 0; y < 8; y++) {
    for (var x = 0; x < 8; x++) {
      hash = (hash << 1) | (g[y * 9 + x] > g[y * 9 + x + 1] ? 1 : 0);
    }
  }
  return hash;
}

/// 64-bit difference hash: grayscale, resize to 9x8, bit = left pixel brighter than right. The old, full-size
/// decode in Dart; [hashBytes] is used now. Kept to check the two agree.
int? dHash(Uint8List bytes) {
  if (bytes.length > Dedupe.maxHashBytes) return null;
  final im = img.decodeImage(bytes, frame: 0); // first frame only, never every frame of a GIF
  if (im == null) return null;
  final s = img.copyResize(img.grayscale(im), width: 9, height: 8, interpolation: img.Interpolation.average);
  var h = 0;
  for (var y = 0; y < 8; y++) {
    for (var x = 0; x < 8; x++) {
      h = (h << 1) | (s.getPixel(x, y).luminance > s.getPixel(x + 1, y).luminance ? 1 : 0);
    }
  }
  return h;
}
