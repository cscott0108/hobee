import 'dart:async';
import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:hobee/archive.dart' show ArchiveConfig;
import 'package:http/http.dart' as http;
import 'package:hobee/net_guard.dart';
import 'package:hobee/public_sources.dart' show RedlibConfig;
import 'package:hobee/server_status.dart';

const listing = '''
<div class="post" id="aaa111"><h2 class="post_title"><a href="/r/pics/comments/aaa111/x/">x</a></h2>
<div class="post_media_content"><img alt="Post image" src="/img/a.jpeg"/></div><div class="post_score" title="1">1</div></div>''';

void main() {
  final t0 = DateTime.utc(2026, 12, 19, 12);
  late List<Uri> asked;
  late List<Map<String, String>> headers;

  setUp(() {
    asked = [];
    headers = [];
    ServerStatus.gap = Duration.zero;
    ServerStatus.now = () => t0;
  });

  tearDown(() {
    ServerStatus.gap = const Duration(seconds: 1);
    ServerStatus.now = DateTime.now;
  });

  test('checks every server once and says how each answered', () async {
    ServerStatus.get = (u, h) async {
      asked.add(u);
      headers.add(h);
      final host = u.host;
      if (host == 'arctic-shift.photon-reddit.com') {
        return http.Response(jsonEncode({'data': [{'created_utc': t0.subtract(const Duration(hours: 50)).millisecondsSinceEpoch ~/ 1000}]}), 200);
      }
      if (host == 'api.pullpush.io') {
        return http.Response(jsonEncode({'data': [{'created_utc': t0.subtract(const Duration(minutes: 20)).millisecondsSinceEpoch ~/ 1000}]}), 200);
      }
      if (u.path.endsWith('.json')) return http.Response('', 403);
      if (u.path.endsWith('.rss')) return http.Response('', 429);
      if (host == Uri.parse(RedlibConfig.order[0]).host) return http.Response('<title>Making sure you are not a bot!</title> anubis', 200);
      if (host == Uri.parse(RedlibConfig.order[1]).host) throw TimeoutException('slow');
      if (host == Uri.parse(RedlibConfig.order[2]).host) return http.Response(listing, 200);
      return http.Response('<html>nothing</html>', 200);
    };
    addTearDown(() => ServerStatus.get = (u, h) => http.get(u, headers: h));
    final got = <int, ServerCheck>{};
    await ServerStatus.run((i, c) => got[i] = c);
    final names = ServerStatus.names;
    expect(got.length, names.length, reason: 'one answer per server');
    expect(asked.length, names.length, reason: 'one request each');
    expect(asked.every((u) => u.toString().contains('pics')), isTrue, reason: 'only a generic public subreddit is asked');
    expect(headers.every((h) => h['User-Agent']!.contains('io.github.cscott0108.hobees')), isTrue, reason: 'honest app name');

    ServerCheck by(String n) => got[names.indexOf(n)]!;
    expect(by('Arctic Shift').state, ServerState.warn);
    expect(by('Arctic Shift').detail, contains('2.1 days old (behind)'));
    expect(by('PullPush').state, ServerState.ok);
    expect(by('PullPush').detail, contains('20 min old'));
    expect(by('Reddit JSON').detail, 'Blocked (HTTP 403)');
    expect(by('Reddit RSS').detail, 'Rate-limited (HTTP 429)');
    final rl = [for (final b in RedlibConfig.order) by('Redlib · ${Uri.parse(b).host}')];
    expect(rl[0].detail, startsWith('Bot check page'));
    expect(rl[1].detail, 'No answer in 10 s');
    expect(rl[2].state, ServerState.ok);
    expect(rl[2].detail, startsWith('Works · 1 post'));
    expect(rl[3].detail, startsWith('No posts'));
  });

  test('stops when the screen closes', () async {
    ServerStatus.get = (u, h) async {
      asked.add(u);
      return http.Response('', 404);
    };
    addTearDown(() => ServerStatus.get = (u, h) => http.get(u, headers: h));
    await ServerStatus.run((i, c) {}, go: () => asked.length < 2);
    expect(asked.length, 2);
  });

  test('PullPush gets your key; a tap shows each server\'s full reply without the query', () async {
    ArchiveConfig.pullpushKey.value = 'sample-key';
    addTearDown(() => ArchiveConfig.pullpushKey.value = '');
    ServerStatus.get = (u, h) async {
      asked.add(u);
      headers.add(h);
      if (u.host == 'api.pullpush.io') return http.Response('{"error":"Invalid API key"}', 401);
      if (u.host == 'www.reddit.com') throw TimeoutException('slow');
      return http.Response('{"data":[]}', 200);
    };
    addTearDown(() => ServerStatus.get = (u, h) => http.get(u, headers: h));
    final got = <int, ServerCheck>{};
    await ServerStatus.run((i, c) => got[i] = c);
    final names = ServerStatus.names;
    ServerCheck by(String n) => got[names.indexOf(n)]!;

    final pp = headers[asked.indexWhere((u) => u.host == 'api.pullpush.io')];
    expect(pp['X-API-Key'], 'sample-key');
    expect(pp['Authorization'], 'Bearer sample-key');
    final arc = headers[asked.indexWhere((u) => u.host == 'arctic-shift.photon-reddit.com')];
    expect(arc.containsKey('X-API-Key'), isFalse, reason: 'the key only goes to PullPush');

    final raw = by('PullPush').raw!;
    expect(raw, startsWith('HTTP 401 from https://api.pullpush.io/reddit/search/submission/'));
    expect(raw, contains('Invalid API key'));
    expect(raw, isNot(contains('?')), reason: 'no query in the reply text');
    expect(by('Arctic Shift').raw, contains('{"data":[]}'));
    expect(by('Reddit JSON').detail, 'No answer in 10 s');
    expect(by('Reddit JSON').raw, startsWith('No answer in 10 s\nfrom https://www.reddit.com/r/pics/new.json'));
  });

  test('connection line names the network and a VPN', () {
    expect(connectionText(const NetInfo(NetType.wifi, vpn: true)), startsWith('Wi-Fi · VPN on'));
    expect(connectionText(const NetInfo(NetType.cellular)), 'Mobile data · no VPN');
    expect(connectionText(null), 'Connection: unknown');
  });
}
