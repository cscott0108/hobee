import 'error_text.dart';
import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

/// No-login public sources for a user's submitted posts: Reddit RSS and Redlib (HTML).
/// Each returns reddit-JSON-shaped maps so Post.fromJson / parseMedia handle them.
class PublicPage {
  final List<Map<String, dynamic>> rows;
  final String? after; // t3_ fullname for the next page, null = end
  final String via; // e.g. 'redlib.ducks.party'
  PublicPage(this.rows, this.after, this.via);
}

class PublicFail implements Exception {
  final String why, detail;
  PublicFail(this.why, this.detail);
  @override
  String toString() => why;
}

/// How much of your Following list your own Redlib keeps fresh while the archive is behind.
enum KeepFresh {
  /// Your 30 most-viewed pages only (what public instances always get).
  favourites,

  /// Those, plus a slice of the others each pass, taking turns through the whole list.
  rotation,

  /// Those, plus all the others each pass, until the pass is done or its time is up.
  all,
}

class RedlibConfig {
  /// Official list: github.com/redlib-org/redlib-instances (tested 2026-10-24; redlib.ducks.party served full HTML).
  static const defaults = [
    'https://redlib.ducks.party',
    'https://redlib.privacyredirect.com',
    'https://red.artemislena.eu',
    'https://redlib.privadency.com',
    'https://redlib.catsarch.com',
    'https://safereddit.com',
  ];
  static final preferred = ValueNotifier<String>(defaults.first);
  static final enabled = ValueNotifier<bool>(true);
  static final rssEnabled = ValueNotifier<bool>(true);

  /// Your own instance only (a SecuRDP app link): never fall back to the public instances.
  static final onlyOwn = ValueNotifier<bool>(true);

  /// Load Reddit's pictures and videos through your own instance too, not straight from Reddit. Off by default.
  static final mediaVia = ValueNotifier<bool>(false);

  /// Your own instance: which pages the mirror pass keeps fresh (Settings → Redlib → Keep fresh).
  static final keepFresh = ValueNotifier<KeepFresh>(KeepFresh.rotation);

  /// Your own instance: 3 s between mirror requests while your pages catch up, instead of 10 s (then 5 s in
  /// background runs, so their 8 minutes fit every page). Off by default;
  /// turns itself off at the first rate limit (HTTP 429).
  static final fastCatchUp = ValueNotifier<bool>(false);

  /// Your own instance: the next mirror pass checks every page once (Settings → Redlib → Catch up once), then
  /// Keep fresh goes on as set. Saved on its own, so the background task sees it and can clear it.
  static final catchUpOnce = ValueNotifier<bool>(false);

  static Future<void> setCatchUpOnce(bool v) async {
    catchUpOnce.value = v;
    await (await SharedPreferences.getInstance()).setBool('redlibCatchUpOnce', v);
  }

  /// Whether a catch-up is waiting, read fresh (the app or the background task may have changed it).
  static Future<bool> catchUpPending() async {
    final sp = await SharedPreferences.getInstance();
    await sp.reload();
    return catchUpOnce.value = sp.getBool('redlibCatchUpOnce') ?? false;
  }

  /// SecuRDP's app-link key, for links set to "Only apps I allow"; sent as [keyHeader] to your own instance only.
  static final key = ValueNotifier<String?>(null);
  static const keyHeader = 'X-SecuRDP-Key';

  static Future<void> load() async {
    final sp = await SharedPreferences.getInstance();
    preferred.value = sp.getString('redlibInstance') ?? defaults.first;
    enabled.value = sp.getBool('redlibOn') ?? true;
    rssEnabled.value = sp.getBool('rssOn') ?? true;
    onlyOwn.value = sp.getBool('redlibOnlyOwn') ?? true;
    mediaVia.value = sp.getBool('redlibMedia') ?? false;
    final kf = sp.getString('redlibKeepFresh');
    keepFresh.value = KeepFresh.values.firstWhere((v) => v.name == kf, orElse: () => KeepFresh.rotation);
    fastCatchUp.value = sp.getBool('redlibFastCatchUp') ?? false;
    catchUpOnce.value = sp.getBool('redlibCatchUpOnce') ?? false;
    key.value = sp.getString('securdpKey');
  }

  static Future<void> save() async {
    final sp = await SharedPreferences.getInstance();
    await sp.setString('redlibInstance', preferred.value);
    await sp.setBool('redlibOn', enabled.value);
    await sp.setBool('rssOn', rssEnabled.value);
    await sp.setBool('redlibOnlyOwn', onlyOwn.value);
    await sp.setBool('redlibMedia', mediaVia.value);
    await sp.setString('redlibKeepFresh', keepFresh.value.name);
    await sp.setBool('redlibFastCatchUp', fastCatchUp.value);
    final k = key.value;
    k == null ? await sp.remove('securdpKey') : await sp.setString('securdpKey', k);
  }

  /// A plain-http address on this phone (127.0.0.1 or localhost): a SecuRDP app link's end of the tunnel. The
  /// only plain-http addresses Hobees accepts (and the only ones Android lets it use).
  static bool isLoopback(String url) {
    final u = Uri.tryParse(url.trim());
    return u != null && u.scheme == 'http' && (u.host == '127.0.0.1' || u.host == 'localhost') && u.hasPort;
  }

  /// Whether [url] is acceptable as the preferred instance: https, or a loopback app link with its port.
  static bool validInstance(String url) => url.trim().startsWith('https://') || isLoopback(url);

  /// The preferred instance is your own, through a SecuRDP app link.
  static bool get own => isLoopback(preferred.value);

  /// Only your own instance is used.
  static bool get onlyThis => own && onlyOwn.value;

  /// Pictures and videos come through your own instance.
  static bool get mediaThrough => own && mediaVia.value;

  /// [u] goes to your own instance.
  static bool isOwnUrl(Uri u) {
    if (!own) return false;
    final p = Uri.parse(preferred.value.trim());
    return u.scheme == p.scheme && u.host == p.host && u.port == p.port;
  }

  /// The SecuRDP key header for a request to [u], when one is set and [u] is your own instance.
  static Map<String, String> headersFor(Uri u) {
    final k = key.value;
    return k != null && k.isNotEmpty && isOwnUrl(u) ? {keyHeader: k} : const {};
  }

  static List<String> get order {
    final p = preferred.value.replaceAll(RegExp(r'/+$'), '');
    if (onlyThis) return [p];
    return [p, ...defaults.where((d) => d != p)];
  }
}

/// Remembers that live Reddit refused Hobees, so the next profiles skip it and go straight to the archives instead
/// of waiting on requests that will fail again. Asked again after [pause], or on "Try live again".
class LiveGate {
  static const pause = Duration(minutes: 20);
  static DateTime? _until;
  @visibleForTesting
  static DateTime Function() now = DateTime.now;

  /// When Reddit is asked again; null when it isn't being skipped.
  static DateTime? get until => _until != null && now().isBefore(_until!) ? _until : null;
  static bool get skip => until != null;

  static void block() => _until = now().add(pause);
  static void reset() => _until = null;

  /// Did Reddit's own listing refuse apps (403, 429, a block page)? Not a flaky connection, and not a 404: that can
  /// be one deleted user.
  static bool isRefusal(String why) => RegExp(r'HTTP (401|403|429|451)|HTML page').hasMatch(why);
}

String _snip(String b) => bodySnippet(b);

String _unhtml(String s) => s
    .replaceAll('&lt;', '<')
    .replaceAll('&gt;', '>')
    .replaceAll('&quot;', '"')
    .replaceAll('&#39;', "'")
    .replaceAll('&#32;', ' ')
    .replaceAll('&#38;', '&')
    .replaceAll('&amp;', '&');

Future<http.Response> _get(Uri u, String ua, String accept, {Duration limit = const Duration(seconds: 20), String? cookie}) async {
  try {
    return await http.get(u, headers: {'User-Agent': ua, 'Accept': accept, 'Cookie': ?cookie, ...RedlibConfig.headersFor(u)})
        .timeout(limit);
  } on TimeoutException {
    throw PublicFail('timed out', 'No response in ${limit.inSeconds} s from ${u.host}');
  } catch (e) {
    throw PublicFail('network error', '$e');
  }
}

/// A reply's text as UTF-8. Redlib sends `text/html` without a charset, which the http package reads as Latin-1:
/// emoji and other symbols in titles came out as "ð" and boxes.
@visibleForTesting
String replyText(http.Response r) => utf8.decode(r.bodyBytes, allowMalformed: true);

void _check(http.Response r, Uri u) {
  if (r.statusCode == 200) return;
  final d = 'HTTP ${r.statusCode} from $u\n${_snip(r.body)}';
  if (r.statusCode == 429) throw PublicFail('rate-limited (HTTP 429)', d);
  throw PublicFail('unavailable (HTTP ${r.statusCode})', d);
}

/// The size Redlib gives a post's media: `<svg width="1080px" height="1350px">` around a picture (or a gallery's
/// thumbnail), `<video … width="720" height="1280">`. Saved as the preview's size, which sets the tile's shape;
/// without it the grid draws the tile square.
/// Only these two forms: Redlib's link-icon placeholder (`<svg viewBox=… width="140" height="53">`) is no size.
final _redlibSize = RegExp(r'<svg\b[^>]*?\swidth="(\d+)px"\s+height="(\d+)px"|<video\b[^>]*?\swidth="(\d+)"\s+height="(\d+)"');

void _size(Map<String, dynamic> d, String html) {
  final m = _redlibSize.firstMatch(html);
  if (m == null) return;
  final w = int.parse(m.group(1) ?? m.group(3)!), h = int.parse(m.group(2) ?? m.group(4)!);
  if (w <= 0 || h <= 0) return;
  final pv = (d['preview'] as Map<String, dynamic>?) ?? (d['preview'] = <String, dynamic>{});
  final imgs = (pv['images'] as List?) ?? (pv['images'] = <dynamic>[<String, dynamic>{'source': <String, dynamic>{}, 'resolutions': []}]);
  final src = (imgs.first as Map)['source'] as Map;
  src['width'] = w;
  src['height'] = h;
}

/// Fill url / thumbnail / is_gallery / post_hint from a media link.
void _media(Map<String, dynamic> d, String? link, String? thumb) {
  if (thumb != null && thumb.isNotEmpty) {
    d['thumbnail'] = thumb;
    d['preview'] = <String, dynamic>{
      'images': [
        {'source': <String, dynamic>{'url': thumb}, 'resolutions': []}
      ]
    };
  }
  if (link == null) return;
  d['url'] = link;
  if (link.contains('/gallery/')) d['is_gallery'] = true;
  if (link.contains('i.redd.it') || RegExp(r'\.(jpe?g|png|webp)(\?|$)').hasMatch(link)) d['post_hint'] = 'image';
}

class RedditRss {
  /// https://www.reddit.com/user/NAME/submitted/.rss?limit=100&after=t3_x (Atom). 200 from the box; 429 on bursts.
  static final _cache = <String, (DateTime, PublicPage)>{};
  static DateTime? _blockedUntil;
  static const cacheFor = Duration(minutes: 10);

  /// Seconds from a Retry-After header (delta form only), clamped to 1..30, default 5.
  static int retryAfter(String? h) => (int.tryParse((h ?? '').trim()) ?? 5).clamp(1, 30);

  static Future<PublicPage> page(String name, String? after, String ua) async {
    final key = '${name.toLowerCase()}|$after';
    final hit = _cache[key];
    if (hit != null && DateTime.now().difference(hit.$1) < cacheFor) return hit.$2;
    final until = _blockedUntil;
    if (until != null && DateTime.now().isBefore(until)) {
      throw PublicFail('rate-limited (HTTP 429)', 'Reddit asked to wait; skipping RSS until ${shortTime(until)}');
    }
    final u = Uri.https('www.reddit.com', '/user/$name/submitted/.rss', {'limit': '100', 'sort': 'new', 'after': ?after});
    var r = await _get(u, ua, 'application/atom+xml', limit: const Duration(seconds: 10));
    if (r.statusCode == 429) {
      // A short Retry-After is honoured once; a long one means "not now", so the page doesn't wait for it.
      final wait = retryAfter(r.headers['retry-after']);
      if (wait <= 5) {
        await Future.delayed(Duration(seconds: wait));
        r = await _get(u, ua, 'application/atom+xml', limit: const Duration(seconds: 10));
      }
      if (r.statusCode == 429) _blockedUntil = DateTime.now().add(Duration(seconds: retryAfter(r.headers['retry-after']) * 20));
    }
    _check(r, u);
    final body = replyText(r);
    if (!body.contains('<feed')) throw PublicFail('unexpected response (not Atom)', 'from $u\n${_snip(body)}');
    final p = parse(body, name);
    _cache[key] = (DateTime.now(), p);
    return p;
  }

  static PublicPage parse(String body, String name) {
    final rows = <Map<String, dynamic>>[];
    for (final e in body.split('<entry>').skip(1)) {
      final id = RegExp(r'<id>t3_([a-z0-9]+)</id>').firstMatch(e)?.group(1);
      if (id == null) continue;
      final perm = RegExp(r'<link href="https://www\.reddit\.com(/r/[^"]+)"').firstMatch(e)?.group(1) ?? '';
      final sub = RegExp(r'^/r/([^/]+)/').firstMatch(perm)?.group(1) ?? '';
      final title = _unhtml(RegExp(r'<title>(.*?)</title>', dotAll: true).firstMatch(e)?.group(1) ?? '');
      final pub = RegExp(r'<published>([^<]+)</published>').firstMatch(e)?.group(1);
      final author = RegExp(r'<name>/u/([^<]+)</name>').firstMatch(e)?.group(1) ?? name;
      final content = _unhtml(RegExp(r'<content[^>]*>(.*?)</content>', dotAll: true).firstMatch(e)?.group(1) ?? '');
      final link = RegExp(r'<a href="([^"]+)">\[link\]</a>').firstMatch(content)?.group(1);
      final thumb = _unhtml(RegExp(r'<media:thumbnail url="([^"]+)"').firstMatch(e)?.group(1) ?? '');
      final d = <String, dynamic>{
        'id': id, 'name': 't3_$id', 'title': title, 'subreddit': sub, 'author': author, 'permalink': perm,
        'created_utc': pub == null ? 0 : (DateTime.tryParse(pub)?.millisecondsSinceEpoch ?? 0) ~/ 1000,
      };
      _media(d, link == null || link.contains('/comments/') ? null : link, thumb);
      rows.add(d);
    }
    return PublicPage(rows, rows.length >= 25 ? rows.last['name'] as String : null, 'reddit.com RSS');
  }
}

class Redlib {
  /// Redlib's media paths that it serves itself, from Reddit's own media servers.
  static final _proxied = RegExp(r'^/(img|preview|thumb|vid|packaged|packaged-external)/');

  /// The full address of [p] from [base]'s page. Reddit's media goes straight to Reddit, unless [via] (your own
  /// instance with "pictures and videos through it" on), when it stays on the instance.
  /// The full picture behind a listing thumbnail that is a crop of it (`/preview/pre/ID.jpeg?width=140&crop=1:1…`,
  /// what Redlib shows for galleries): its i.redd.it original, through the instance when media goes through it.
  static String? _original(String base, String p, {bool via = false}) {
    final m = RegExp(r'^/preview/pre/([^?#/]+\.(?:jpe?g|png|gif|webp))', caseSensitive: false).firstMatch(_unhtml(p));
    if (m == null) return null;
    final name = m.group(1)!;
    final id = RegExp(r'-v0-([a-z0-9]+\.[a-z]+)$', caseSensitive: false).firstMatch(name)?.group(1) ?? name;
    return via ? '$base/img/$id' : 'https://i.redd.it/$id';
  }

  /// The v.redd.it id in a Redlib video address. Newer Redlibs give most of Reddit's videos as
  /// `/packaged/ID/muxed-high.mp4?…&e=…&s=…` (one file with sound). That address expires, so the id is what's kept.
  static final _videoId = RegExp(r'^/(?:vid|packaged)/([A-Za-z0-9]+)/');

  static String _abs(String base, String p, {bool via = false}) {
    p = _unhtml(p);
    if (via && _proxied.hasMatch(p)) return '$base$p';
    if (p.startsWith('/img/')) return 'https://i.redd.it/${p.substring(5)}';
    if (p.startsWith('/preview/pre/')) return 'https://preview.redd.it/${p.substring(13)}';
    if (p.startsWith('/preview/external-pre/')) return 'https://external-preview.redd.it/${p.substring(22)}';
    final v = _videoId.firstMatch(p);
    if (v != null) return 'https://v.redd.it/${v.group(1)}';
    if (p.startsWith('/packaged-external/')) return 'https://external-packaged-media.redd.it/${p.substring(19)}';
    final rg = RegExp(r'^/redgifs/([A-Za-z]+)').firstMatch(p);
    if (rg != null) return 'https://www.redgifs.com/watch/${rg.group(1)!.toLowerCase()}';
    final t = RegExp(r'^/thumb/([a-z])/(.+)$').firstMatch(p);
    if (t != null) return 'https://${t.group(1)}.thumbs.redditmedia.com/${t.group(2)}';
    return p.startsWith('http') ? p : '$base$p';
  }

  static int _date(String s) {
    // "Oct 09 2026, 16:14:29 UTC"
    const mon = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
    final m = RegExp(r'(\w{3}) (\d+) (\d{4}), (\d+):(\d+):(\d+)').firstMatch(s);
    if (m == null) return 0;
    final mi = mon.indexOf(m.group(1)!) + 1;
    return DateTime.utc(int.parse(m.group(3)!), mi, int.parse(m.group(2)!), int.parse(m.group(4)!), int.parse(m.group(5)!),
                int.parse(m.group(6)!))
            .millisecondsSinceEpoch ~/
        1000;
  }

  static PublicPage parse(String base, String html, String name) {
    final rows = <Map<String, dynamic>>[];
    final host = Uri.parse(base).host;
    final via = RedlibConfig.mediaThrough && RedlibConfig.isOwnUrl(Uri.parse(base));
    // Split at each post's own div only, not at the post_media_content / post_score divs inside it.
    for (final b0 in html.split(RegExp(r'<div class="post(?=[ "])')).skip(1)) {
      // "post", "post stickied", and on NSFW pages "post post_blurred" (any extra classes are fine).
      final head = RegExp(r'^((?: [a-z_]+)*)" id="').firstMatch(b0);
      if (head == null) continue;
      final stickied = head.group(1)!.split(' ').contains('stickied');
      final b = b0.substring(head.end);
      final id = RegExp(r'^([a-z0-9]+)"').firstMatch(b)?.group(1);
      if (id == null) continue;
      final tm = RegExp(r'<h2 class="post_title">.*?<a href="(/r/[^"]+/comments/[^"]+)">(.*?)</a>', dotAll: true).firstMatch(b);
      if (tm == null) continue;
      final perm = _unhtml(tm.group(1)!);
      final sub = RegExp(r'^/r/([^/]+)/').firstMatch(perm)?.group(1) ?? '';
      final author = RegExp(r'class="post_author[^"]*" href="/u/([^"]+)"').firstMatch(b)?.group(1) ?? name;
      final created = _date(RegExp(r'class="created" title="([^"]+)"').firstMatch(b)?.group(1) ?? '');
      final d = <String, dynamic>{
        'id': id, 'name': 't3_$id', 'title': _unhtml(tm.group(2)!.replaceAll(RegExp(r'<[^>]+>'), '').trim()),
        'subreddit': sub, 'author': author, 'permalink': perm, 'created_utc': created,
        if (stickied) 'stickied': true,
        // Redlib marks 18+ posts next to the title (or blurs them): kept, so "Hide 18+ posts" works on them too.
        if (head.group(1)!.split(' ').contains('post_blurred') || b.substring(0, b.indexOf('</h2>') > 0 ? b.indexOf('</h2>') : 0).contains('class="nsfw"'))
          'over_18': true,
      };
      final mediaEnd = b.indexOf('class="post_score"');
      final mb = mediaEnd > 0 ? b.substring(0, mediaEnd) : b;
      final vid = RegExp(r'src="(/vid/[^"]+|/packaged/[^"]+|/packaged-external/[^"]+|/redgifs/[^"]+)"').firstMatch(mb)?.group(1);
      final poster = RegExp(r'poster="([^"]+)"').firstMatch(mb)?.group(1);
      final img = RegExp(r'href="(/img/[^"]+|/preview/pre/[^"]+)" class="post_media_image').firstMatch(mb)?.group(1) ??
          RegExp(r'src="(/img/[^"]+)"').firstMatch(mb)?.group(1);
      final thumb = RegExp(r'src="(/thumb/[^"]+|/preview/[^"]+)"').firstMatch(mb)?.group(1);
      final gallery = mb.contains('<span>gallery</span>');
      if (vid != null) {
        _media(d, _abs(base, vid, via: via), poster == null ? null : _abs(base, poster, via: via));
        final vm = _videoId.firstMatch(vid);
        if (vid.startsWith('/packaged-external/')) {
          // Reddit's own MP4 copy of a clip from another site.
          (d['preview'] as Map? ?? (d['preview'] = <String, dynamic>{}))['reddit_video_preview'] = {'fallback_url': d['url']};
        } else if (via && vm != null) {
          // Played through the instance: its HLS copy (with sound) first, its MP4 as the backup.
          (d['preview'] as Map? ?? (d['preview'] = <String, dynamic>{}))['reddit_video_preview'] = {
            'fallback_url': '$base${_unhtml(vid)}',
            'hls_url': '$base/hls/${vm.group(1)}/HLSPlaylist.m3u8',
          };
        }
      } else if (img != null) {
        final u = _abs(base, img, via: via);
        _media(d, u, u);
      } else if (gallery) {
        _media(d, 'https://www.reddit.com/gallery/$id', thumb == null ? null : (_original(base, thumb, via: via) ?? _abs(base, thumb, via: via)));
      } else if (thumb != null) {
        final o = _original(base, thumb, via: via);
        _media(d, o, o ?? _abs(base, thumb, via: via));
      }
      // Sizes only from the post's own picture or video: a thumbnail's size is a small crop's, not the picture's.
      if (d['preview'] != null || d['url'] != null) _size(d, mb.contains('class="post_thumbnail') ? '' : mb);
      rows.add(d);
    }
    final next = RegExp(r'href="\?[^"]*after=(t3_[a-z0-9]+)"').firstMatch(html)?.group(1);
    return PublicPage(rows, next, host);
  }

  /// Anubis / "verifying your browser" interstitials that some instances serve instead of the listing.
  static bool isChallenge(String body) {
    final t = body.length > 4000 ? body.substring(0, 4000).toLowerCase() : body.toLowerCase();
    return t.contains('not a bot') || t.contains('verifying your browser') || t.contains('anubis');
  }

  /// Redlib's own settings, sent as its settings cookie: show NSFW posts, unblurred, like any other post.
  static const prefs = 'show_nsfw=on; blur_nsfw=off';

  /// One instance's time limit, and when to stop trying further ones: a stalled one shouldn't hold the page.
  static const instanceLimit = Duration(seconds: 8), budget = Duration(seconds: 16);

  /// Your own instance's time limit: it goes through a tunnel to your home connection, then on to Reddit.
  static const ownLimit = Duration(seconds: 20);

  /// Why your own instance failed when its SecuRDP link is down, or refused Hobees' key.
  static const notConnected = 'secure path not connected', keyRefused = 'SecuRDP refused the key';

  /// Tries the preferred instance, then the next ones, until one returns a real listing or [budget] is used up.
  static Future<PublicPage> page(String name, String? after, String ua) => _listing('/user/$name/submitted', name, after, ua);

  /// Newest posts of r/[sub] (the first page, or the page after post [after]).
  static Future<PublicPage> subNew(String sub, String ua, {String? after}) => _listing('/r/$sub/new', '', after, ua);

  /// The instance that last served a real listing; tried first next time, so a run of requests doesn't keep
  /// knocking on instances that refuse.
  static String? _good;

  /// The instance Hobees is using now (the last that served a listing), if any.
  static String? get inUse => _good;
  @visibleForTesting
  static void resetGood() => _good = null;

  static Future<PublicPage> _listing(String path, String name, String? after, String ua) =>
      _eachInstance(path, {'sort': 'new', 'after': ?after}, ua, (base, u, body) {
        if (!body.contains('class="post') && !body.contains('id="posts"')) {
          throw PublicFail('no listing (challenge/blocked page)', 'from $u\n${_snip(body)}');
        }
        final p = parse(base, body, name);
        // An empty first page usually means a broken parse or an instance hiding the user: try the next one.
        if (p.rows.isEmpty && after == null) {
          throw PublicFail('empty page', 'from $u');
        }
        return p;
      });

  /// The pictures of a gallery post, read from its page ([perm]: '/r/sub/comments/id/…'): the listing only
  /// carries the first. Empty when the page has no gallery.
  static Future<List<String>> galleryOf(String perm, String ua) =>
      _eachInstance(perm, const {}, ua, (base, u, body) {
        if (!body.contains('class="post')) throw PublicFail('no post (challenge/blocked page)', 'from $u\n${_snip(body)}');
        return galleryPictures(base, body);
      });

  /// The pictures in a post page's `<div class="gallery">`, in order.
  @visibleForTesting
  static List<String> galleryPictures(String base, String html) {
    final g = RegExp(r'<div class="gallery">([\s\S]*?)</div>').firstMatch(html)?.group(1);
    if (g == null) return const [];
    final via = RedlibConfig.mediaThrough && RedlibConfig.isOwnUrl(Uri.parse(base));
    return {
      for (final m in RegExp(r'<figure>\s*<a href="([^"]+)"').allMatches(g)) _abs(base, m.group(1)!, via: via),
    }.toList();
  }

  /// Asks each instance in turn (the last good one first) for [path]; [read] turns a reply into the result or
  /// throws [PublicFail] to try the next.
  static Future<T> _eachInstance<T>(String path, Map<String, String> query, String ua, T Function(String base, Uri u, String body) read) async {
    final fails = <String>[];
    final sw = Stopwatch()..start();
    final good = _good;
    final order = [?good, ...RedlibConfig.order.where((b) => b != good)];
    for (final base in order) {
      if (sw.elapsed > budget) break;
      final u0 = Uri.parse('$base$path');
      final u = query.isEmpty ? u0 : u0.replace(queryParameters: query);
      final mine = RedlibConfig.isOwnUrl(u);
      try {
        final http.Response r;
        try {
          r = await _get(u, ua, 'text/html', limit: mine ? ownLimit : instanceLimit, cookie: prefs);
        } on PublicFail catch (e) {
          // Your own instance: a refused, reset or empty connection is the SecuRDP link being down.
          if (mine && e.why == 'network error') throw PublicFail(notConnected, e.detail);
          rethrow;
        }
        if (mine && r.statusCode == 403 && r.headers['x-securdp'] == 'key-refused') {
          throw PublicFail(keyRefused, 'from $u');
        }
        final body = replyText(r);
        if (mine && r.statusCode == 200 && body.isEmpty) throw PublicFail(notConnected, 'empty reply from $u');
        _check(r, u);
        if (Redlib.isChallenge(body)) {
          throw PublicFail('bot check page', 'from $u\n${_snip(body)}');
        }
        final out = read(base, u, body);
        _good = base;
        return out;
      } on PublicFail catch (e) {
        // Only your own instance: say what went wrong with it (not connected, key refused, …), not "all failed".
        if (RedlibConfig.onlyThis) throw PublicFail(e.why, '${Uri.parse(base).host}: ${e.detail}');
        fails.add('${Uri.parse(base).host}: ${e.why}');
      }
    }
    throw PublicFail('all instances failed', fails.join('\n'));
  }
}

