import 'error_text.dart';
import 'dart:async';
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

  static Future<void> load() async {
    final sp = await SharedPreferences.getInstance();
    preferred.value = sp.getString('redlibInstance') ?? defaults.first;
    enabled.value = sp.getBool('redlibOn') ?? true;
    rssEnabled.value = sp.getBool('rssOn') ?? true;
  }

  static Future<void> save() async {
    final sp = await SharedPreferences.getInstance();
    await sp.setString('redlibInstance', preferred.value);
    await sp.setBool('redlibOn', enabled.value);
    await sp.setBool('rssOn', rssEnabled.value);
  }

  static List<String> get order {
    final p = preferred.value.replaceAll(RegExp(r'/+$'), '');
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
    return await http.get(u, headers: {'User-Agent': ua, 'Accept': accept, 'Cookie': ?cookie}).timeout(limit);
  } on TimeoutException {
    throw PublicFail('timed out', 'No response in ${limit.inSeconds} s from ${u.host}');
  } catch (e) {
    throw PublicFail('network error', '$e');
  }
}

void _check(http.Response r, Uri u) {
  if (r.statusCode == 200) return;
  final d = 'HTTP ${r.statusCode} from $u\n${_snip(r.body)}';
  if (r.statusCode == 429) throw PublicFail('rate-limited (HTTP 429)', d);
  throw PublicFail('unavailable (HTTP ${r.statusCode})', d);
}

/// Fill url / thumbnail / is_gallery / post_hint from a media link.
void _media(Map<String, dynamic> d, String? link, String? thumb) {
  if (thumb != null && thumb.isNotEmpty) {
    d['thumbnail'] = thumb;
    d['preview'] = {
      'images': [
        {'source': {'url': thumb}, 'resolutions': []}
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
    final body = r.body;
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
  static String _abs(String base, String p) {
    p = _unhtml(p);
    if (p.startsWith('/img/')) return 'https://i.redd.it/${p.substring(5)}';
    if (p.startsWith('/preview/pre/')) return 'https://preview.redd.it/${p.substring(13)}';
    if (p.startsWith('/preview/external-pre/')) return 'https://external-preview.redd.it/${p.substring(22)}';
    final v = RegExp(r'^/vid/([A-Za-z0-9]+)/').firstMatch(p);
    if (v != null) return 'https://v.redd.it/${v.group(1)}';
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
      };
      final mediaEnd = b.indexOf('class="post_score"');
      final mb = mediaEnd > 0 ? b.substring(0, mediaEnd) : b;
      final vid = RegExp(r'src="(/vid/[^"]+|/redgifs/[^"]+)"').firstMatch(mb)?.group(1);
      final poster = RegExp(r'poster="([^"]+)"').firstMatch(mb)?.group(1);
      final img = RegExp(r'href="(/img/[^"]+|/preview/pre/[^"]+)" class="post_media_image').firstMatch(mb)?.group(1) ??
          RegExp(r'src="(/img/[^"]+)"').firstMatch(mb)?.group(1);
      final thumb = RegExp(r'src="(/thumb/[^"]+|/preview/[^"]+)"').firstMatch(mb)?.group(1);
      final gallery = mb.contains('<span>gallery</span>');
      if (vid != null) {
        _media(d, _abs(base, vid), poster == null ? null : _abs(base, poster));
      } else if (img != null) {
        final u = _abs(base, img);
        _media(d, u, u);
      } else if (gallery) {
        _media(d, 'https://www.reddit.com/gallery/$id', thumb == null ? null : _abs(base, thumb));
      } else if (thumb != null) {
        _media(d, null, _abs(base, thumb));
      }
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

  static Future<PublicPage> _listing(String path, String name, String? after, String ua) async {
    final fails = <String>[];
    final sw = Stopwatch()..start();
    final good = _good;
    final order = [?good, ...RedlibConfig.order.where((b) => b != good)];
    for (final base in order) {
      if (sw.elapsed > budget) break;
      final u = Uri.parse('$base$path').replace(queryParameters: {'sort': 'new', 'after': ?after});
      try {
        final r = await _get(u, ua, 'text/html', limit: instanceLimit, cookie: prefs);
        _check(r, u);
        if (Redlib.isChallenge(r.body)) {
          throw PublicFail('bot check page', 'from $u\n${_snip(r.body)}');
        }
        if (!r.body.contains('class="post') && !r.body.contains('id="posts"')) {
          throw PublicFail('no listing (challenge/blocked page)', 'from $u\n${_snip(r.body)}');
        }
        final p = parse(base, r.body, name);
        // An empty first page usually means a broken parse or an instance hiding the user: try the next one.
        if (p.rows.isEmpty && after == null) {
          throw PublicFail('empty page', 'from $u');
        }
        _good = base;
        return p;
      } on PublicFail catch (e) {
        fails.add('${Uri.parse(base).host}: ${e.why}');
      }
    }
    throw PublicFail('all instances failed', fails.join('\n'));
  }
}

