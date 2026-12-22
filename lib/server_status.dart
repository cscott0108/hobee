import 'dart:async';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'archive.dart' show ArchiveConfig, hobeesUserAgent;
import 'archive_lag.dart';
import 'net_guard.dart';
import 'public_sources.dart' show Redlib, RedlibConfig;

enum ServerState { checking, ok, warn, fail }

/// One server's answer to a status check.
class ServerCheck {
  final String name, detail;
  final ServerState state;
  final int ms;

  /// The server's own reply (HTTP code, address and the start of the body) or the error, shown on tap.
  final String? raw;
  const ServerCheck(this.name, this.state, this.detail, {this.ms = 0, this.raw});
  ServerCheck withRaw(String? r) => ServerCheck(name, state, detail, ms: ms, raw: r);
}

/// A one-off look at every server Hobees reads from: one small request each, [gap] apart, for a busy public
/// subreddit's newest posts ([probeSub]), so nothing about your lists is sent. Runs only while the screen is open.
class ServerStatus {
  static const probeSub = 'pics';
  static const limit = Duration(seconds: 10);

  /// Pause between servers. Test seam.
  @visibleForTesting
  static Duration gap = const Duration(seconds: 1);

  /// The HTTP GET. Test seam.
  @visibleForTesting
  static Future<http.Response> Function(Uri u, Map<String, String> headers) get =
      (u, h) => http.get(u, headers: h).timeout(limit);

  @visibleForTesting
  static DateTime Function() now = DateTime.now;

  static List<(String, Future<ServerCheck> Function(String))> _probes() => [
        ('Arctic Shift', (n) => _archive(n, Uri.https('arctic-shift.photon-reddit.com', '/api/posts/search', {'subreddit': probeSub, 'limit': '1', 'sort': 'desc'}))),
        ('PullPush', (n) => _archive(n, Uri.https('api.pullpush.io', '/reddit/search/submission/', {'subreddit': probeSub, 'size': '1', 'sort': 'desc', 'sort_type': 'created_utc'}),
            extra: _pullpushKey())),
        ('Reddit JSON', (n) => _reddit(n, Uri.https('www.reddit.com', '/r/$probeSub/new.json', {'limit': '1'}), 'application/json')),
        ('Reddit RSS', (n) => _reddit(n, Uri.https('www.reddit.com', '/r/$probeSub/new/.rss', {'limit': '1'}), 'application/atom+xml')),
        for (final b in RedlibConfig.order)
          RedlibConfig.isOwnUrl(Uri.parse(b))
              ? ('Your Redlib (SecuRDP) · ${Uri.parse(b).authority}', (n) => _own(n, b))
              : ('Redlib · ${Uri.parse(b).host}', (n) => _redlib(n, b)),
      ];

  /// Your PullPush key, sent the same way the archive requests send it.
  static Map<String, String> _pullpushKey() {
    final k = ArchiveConfig.pullpushKey.value;
    return k.isEmpty ? const {} : {'Authorization': 'Bearer $k', 'X-API-Key': k};
  }

  /// The last reply [_timed] got; checks run one at a time, so it belongs to the check that just ran.
  static String? _lastRaw;

  /// The servers, in the order they are checked.
  static List<String> get names => [for (final p in _probes()) p.$1];

  /// Checks each server in turn; [onResult] gets each answer as it comes. Stops early once [go] says so.
  static Future<void> run(void Function(int i, ServerCheck c) onResult, {bool Function()? go}) async {
    final probes = _probes();
    for (var i = 0; i < probes.length; i++) {
      if (go != null && !go()) return;
      if (i > 0) await Future<void>.delayed(gap);
      final (name, check) = probes[i];
      ServerCheck c;
      _lastRaw = null;
      try {
        c = (await check(name)).withRaw(_lastRaw);
      } on TimeoutException {
        c = ServerCheck(name, ServerState.fail, 'No answer in ${limit.inSeconds} s', raw: _lastRaw ?? 'No answer in ${limit.inSeconds} s');
      } catch (e) {
        c = ServerCheck(name, ServerState.fail, 'Could not connect', raw: _lastRaw ?? '$e');
      }
      onResult(i, c);
    }
  }

  static Future<(http.Response, int)> _timed(Uri u, String accept, {String? cookie, Map<String, String> extra = const {}}) async {
    final sw = Stopwatch()..start();
    final http.Response r;
    try {
      r = await get(u, {'User-Agent': hobeesUserAgent, 'Accept': accept, 'Cookie': ?cookie, ...RedlibConfig.headersFor(u), ...extra});
    } catch (e) {
      _lastRaw = '${e is TimeoutException ? 'No answer in ${limit.inSeconds} s' : '$e'}\nfrom ${_where(u)}';
      rethrow;
    }
    final body = r.body.trim();
    _lastRaw = 'HTTP ${r.statusCode} from ${_where(u)} · ${sw.elapsedMilliseconds} ms'
        '${body.isEmpty ? '' : '\n\n${body.length > 600 ? '${body.substring(0, 600)}…' : body}'}';
    return (r, sw.elapsedMilliseconds);
  }

  /// The address without its query, so a key can never show up in the reply text.
  static String _where(Uri u) => u.replace(query: '').toString().replaceAll(RegExp(r'\?$'), '');

  static String _http(int code) => switch (code) {
        403 => 'Blocked (HTTP 403)',
        404 => 'Not found (HTTP 404)',
        429 => 'Rate-limited (HTTP 429)',
        _ => 'Unavailable (HTTP $code)',
      };

  static String ageText(Duration d) => d.inMinutes < 60 ? '${d.inMinutes < 1 ? 1 : d.inMinutes} min' : lagText(d);

  static Future<ServerCheck> _archive(String name, Uri u, {Map<String, String> extra = const {}}) async {
    final (r, ms) = await _timed(u, 'application/json', extra: extra);
    if (r.statusCode != 200) return ServerCheck(name, ServerState.fail, _http(r.statusCode), ms: ms);
    Object? t;
    try {
      final data = (jsonDecode(r.body) as Map)['data'];
      if (data is List && data.isNotEmpty) t = (data.first as Map)['created_utc'];
    } catch (_) {}
    final secs = t is num ? t.toInt() : int.tryParse('${t ?? ''}');
    if (secs == null) return ServerCheck(name, ServerState.warn, 'Answers, but sent no posts', ms: ms);
    final age = now().difference(DateTime.fromMillisecondsSinceEpoch(secs * 1000));
    final behind = age >= ArchiveLag.threshold;
    return ServerCheck(name, behind ? ServerState.warn : ServerState.ok,
        'Answers · newest post ${ageText(age)} old${behind ? ' (behind)' : ''}', ms: ms);
  }

  static Future<ServerCheck> _reddit(String name, Uri u, String accept) async {
    final (r, ms) = await _timed(u, accept);
    return r.statusCode == 200
        ? ServerCheck(name, ServerState.ok, 'Answers', ms: ms)
        : ServerCheck(name, ServerState.fail, _http(r.statusCode), ms: ms);
  }

  /// Your own instance through the SecuRDP app link: first a page that doesn't ask Reddit (is the tunnel up?),
  /// then the usual listing (does Reddit answer your Redlib?).
  static Future<ServerCheck> _own(String name, String base) async {
    final http.Response r;
    try {
      r = (await _timed(Uri.parse('$base/settings'), 'text/html')).$1;
    } on TimeoutException {
      return ServerCheck(name, ServerState.fail, 'No answer in ${limit.inSeconds} s: SecuRDP link or your Redlib is down');
    } catch (_) {
      return ServerCheck(name, ServerState.fail, 'Secure path not connected: open SecuRDP and connect the app link');
    }
    if (r.statusCode == 403 && r.headers['x-securdp'] == 'key-refused') {
      return ServerCheck(name, ServerState.fail, 'SecuRDP refused the key: Settings → Redlib → Get key');
    }
    if (r.statusCode != 200) return ServerCheck(name, ServerState.fail, 'Tunnel up, but your Redlib answered ${_http(r.statusCode)}');
    final c = await _redlib(name, base);
    return c.state == ServerState.ok ? c : ServerCheck(name, c.state, 'Tunnel up · ${c.detail}', ms: c.ms);
  }

  static Future<ServerCheck> _redlib(String name, String base) async {
    final (r, ms) = await _timed(Uri.parse('$base/r/$probeSub/new').replace(queryParameters: {'sort': 'new'}), 'text/html',
        cookie: Redlib.prefs);
    final using = Redlib.inUse == base ? ' · Hobees is using this one' : '';
    if (r.statusCode != 200) return ServerCheck(name, ServerState.fail, '${_http(r.statusCode)}$using', ms: ms);
    if (Redlib.isChallenge(r.body)) return ServerCheck(name, ServerState.fail, 'Bot check page (keeps apps out)$using', ms: ms);
    final rows = Redlib.parse(base, r.body, '').rows;
    if (rows.isEmpty) return ServerCheck(name, ServerState.fail, 'No posts (blocked or changed page)$using', ms: ms);
    return ServerCheck(name, ServerState.ok, 'Works · ${rows.length} post${rows.length == 1 ? '' : 's'}$using', ms: ms);
  }
}

/// "Wi-Fi · VPN on", "Mobile data · no VPN", …
String connectionText(NetInfo? n) {
  if (n == null) return 'Connection: unknown';
  final base = switch (n.type) {
    NetType.wifi => 'Wi-Fi',
    NetType.cellular => 'Mobile data',
    NetType.ethernet => 'Ethernet',
    NetType.vpn => 'VPN',
    NetType.none => 'Offline',
    NetType.other => 'Other network',
  };
  if (n.type == NetType.vpn) return 'VPN on (servers see the VPN\'s address)';
  return n.vpn ? '$base · VPN on (servers see the VPN\'s address)' : '$base · no VPN';
}

class ServerStatusScreen extends StatefulWidget {
  const ServerStatusScreen({super.key});
  @override
  State<ServerStatusScreen> createState() => _ServerStatusScreenState();
}

class _ServerStatusScreenState extends State<ServerStatusScreen> {
  var rows = <ServerCheck>[];
  NetInfo? net = NetGuard.current.value;
  bool running = false;
  int _run = 0;

  @override
  void initState() {
    super.initState();
    _check();
  }

  Future<void> _check() async {
    final id = ++_run;
    setState(() {
      running = true;
      rows = [for (final n in ServerStatus.names) ServerCheck(n, ServerState.checking, 'Checking…')];
    });
    final n = await NetGuard.read();
    if (mounted && n != null) setState(() => net = n);
    await ServerStatus.run((i, c) {
      if (mounted && id == _run) setState(() => rows[i] = c);
    }, go: () => mounted && id == _run);
    if (mounted && id == _run) setState(() => running = false);
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    Widget icon(ServerState s) => switch (s) {
          ServerState.checking => const SizedBox(width: 22, height: 22, child: CircularProgressIndicator(strokeWidth: 2)),
          ServerState.ok => const Icon(Icons.check_circle, color: Colors.green),
          ServerState.warn => const Icon(Icons.schedule, color: Colors.orange),
          ServerState.fail => Icon(Icons.cancel, color: cs.error),
        };
    return Scaffold(
      appBar: AppBar(title: const Text('Server status'), actions: [
        IconButton(tooltip: 'Check again', icon: const Icon(Icons.refresh), onPressed: running ? null : _check),
      ]),
      body: ListView(children: [
        ListTile(
          key: const Key('server-connection'),
          leading: Icon(net?.vpn == true || net?.type == NetType.vpn ? Icons.vpn_lock : Icons.wifi),
          title: Text(connectionText(net)),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
          child: Text(
            'One small request to each server, a second apart, for r/${ServerStatus.probeSub}\'s newest posts. '
            'Nothing about your lists is sent. Tap a server to see its full reply.',
            style: TextStyle(color: cs.onSurfaceVariant, fontSize: 13),
          ),
        ),
        for (final c in rows)
          ListTile(
            key: Key('server-${c.name}'),
            leading: icon(c.state),
            title: Text(c.name),
            subtitle: Text(c.ms > 0 ? '${c.detail} · ${c.ms} ms' : c.detail),
            trailing: c.raw == null ? null : const Icon(Icons.chevron_right),
            onTap: c.raw == null
                ? null
                : () => showDialog<void>(
                      context: context,
                      builder: (ctx) => AlertDialog(
                        title: Text(c.name),
                        content: SingleChildScrollView(
                            child: SelectableText(c.raw!, style: const TextStyle(fontSize: 12, fontFamily: 'monospace'))),
                        actions: [TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Close'))],
                      ),
                    ),
          ),
      ]),
    );
  }
}
