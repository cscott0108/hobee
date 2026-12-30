import 'package:flutter_test/flutter_test.dart';
import 'package:hobee/models.dart';
import 'package:hobee/net_guard.dart';
import 'package:hobee/public_sources.dart';
import 'package:hobee/server_status.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

const own = 'http://127.0.0.1:8081';

/// One post as Redlib writes it (names made up).
String post(String id, String media) => '''
<div class="post" id="$id">
  <p class="post_header"><a class="post_subreddit" href="/r/sample_sub_a">r/sample_sub_a</a>
  <a class="post_author " href="/u/sample_user_a">u/sample_user_a</a>
  <span class="created" title="Dec 18 2026, 10:00:00 UTC">1d ago</span></p>
  <h2 class="post_title"><a href="/r/sample_sub_a/comments/$id/a_title/">A title</a></h2>
  <div class="post_media_content">$media</div>
  <div class="post_score" title="5">5</div>
</div>''';

final page = [
  post('aaa111', '<a href="/img/pic1.jpeg" class="post_media_image short"><img alt="Post image" src="/img/pic1.jpeg"/></a>'),
  post('bbb222', '<video class="post_media_video short" src="/vid/abc123/720.mp4" poster="/preview/pre/still.jpg?width=640"></video>'),
].join('\n');

void main() {
  tearDown(() {
    RedlibConfig.preferred.value = RedlibConfig.defaults.first;
    RedlibConfig.onlyOwn.value = true;
    RedlibConfig.mediaVia.value = false;
    RedlibConfig.key.value = null;
    NetGuard.decision.value = NetDecision.allow;
    Redlib.resetGood();
  });

  test('only plain http to this phone (with a port) counts as your own instance', () {
    expect(RedlibConfig.isLoopback('http://127.0.0.1:8081'), isTrue);
    expect(RedlibConfig.isLoopback('http://localhost:8090/'), isTrue);
    expect(RedlibConfig.isLoopback('http://192.168.1.93:8080'), isFalse, reason: 'the LAN is not the tunnel');
    expect(RedlibConfig.isLoopback('http://127.0.0.1'), isFalse, reason: 'an app link always has a port');
    expect(RedlibConfig.validInstance('https://red.example'), isTrue);
    expect(RedlibConfig.validInstance('http://red.example'), isFalse);

    expect(RedlibConfig.own, isFalse);
    RedlibConfig.preferred.value = own;
    expect(RedlibConfig.own, isTrue);
    expect(RedlibConfig.order, [own], reason: 'only your own: no public fallback');
    RedlibConfig.onlyOwn.value = false;
    expect(RedlibConfig.order.length, RedlibConfig.defaults.length + 1);
  });

  test('the SecuRDP key goes to your own instance only', () {
    RedlibConfig.preferred.value = own;
    expect(RedlibConfig.headersFor(Uri.parse('$own/r/pics/new')), isEmpty, reason: 'no key set');
    RedlibConfig.key.value = 'k1';
    expect(RedlibConfig.headersFor(Uri.parse('$own/img/a.jpg')), {RedlibConfig.keyHeader: 'k1'});
    expect(RedlibConfig.headersFor(Uri.parse('http://127.0.0.1:9999/x')), isEmpty, reason: 'another port');
    expect(RedlibConfig.headersFor(Uri.parse('https://i.redd.it/a.jpg')), isEmpty);
  });

  test('pictures and videos: straight from Reddit by default, through your Redlib when switched on', () {
    RedlibConfig.preferred.value = own;
    var rows = Redlib.parse(own, page, '').rows;
    expect(rows[0]['url'], 'https://i.redd.it/pic1.jpeg');
    expect(rows[1]['url'], 'https://v.redd.it/abc123');

    RedlibConfig.mediaVia.value = true;
    rows = Redlib.parse(own, page, '').rows;
    expect(rows[0]['url'], '$own/img/pic1.jpeg');
    final video = Post.fromJson(rows[1])!.media.single;
    expect(video.type, MediaType.video);
    expect(video.url, '$own/vid/abc123/720.mp4');
    expect(video.hls, '$own/hls/abc123/HLSPlaylist.m3u8');
    expect(video.thumb, startsWith('$own/preview/pre/still.jpg'));

    // The one-file form a newer Redlib uses.
    final packaged = Post.fromJson(Redlib.parse(own, post('ccc333', '<video src="/packaged/abc123/muxed-high.mp4?e=1&#38;s=x"></video>'), '').rows.single)!.media.single;
    expect(packaged.url, '$own/packaged/abc123/muxed-high.mp4?e=1&s=x');
    expect(packaged.hls, '$own/hls/abc123/HLSPlaylist.m3u8');

    // A public instance's media still goes straight to Reddit.
    rows = Redlib.parse('https://red.example', page, '').rows;
    expect(rows[0]['url'], 'https://i.redd.it/pic1.jpeg');
  });

  test('your own instance: link down, key refused, and the key sent', () async {
    RedlibConfig.preferred.value = own;
    RedlibConfig.key.value = 'k1';
    final sent = <Map<String, String>>[];
    Future<Object?> fail(Future<Object?> Function() f) async {
      try {
        await f();
        return null;
      } catch (e) {
        return e;
      }
    }

    var e = await http.runWithClient(() => fail(() => Redlib.subNew('pics', 'ua')),
        () => MockClient((r) async => throw http.ClientException('Connection refused', r.url)));
    expect(e, isA<PublicFail>().having((f) => f.why, 'why', Redlib.notConnected));

    e = await http.runWithClient(() => fail(() => Redlib.subNew('pics', 'ua')),
        () => MockClient((r) async => http.Response('', 200)));
    expect(e, isA<PublicFail>().having((f) => f.why, 'why', Redlib.notConnected), reason: 'an empty reply');

    e = await http.runWithClient(() => fail(() => Redlib.subNew('pics', 'ua')),
        () => MockClient((r) async => http.Response('', 403, headers: {'x-securdp': 'key-refused'})));
    expect(e, isA<PublicFail>().having((f) => f.why, 'why', Redlib.keyRefused));

    final p = await http.runWithClient(() => Redlib.subNew('pics', 'ua'), () => MockClient((r) async {
          sent.add(r.headers);
          expect(r.url.toString(), startsWith('$own/r/pics/new'));
          return http.Response(page, 200);
        }));
    expect(p.rows, hasLength(2));
    expect(sent.single[RedlibConfig.keyHeader], 'k1');
  });

  test('Wi-Fi safety\'s pause never blocks this phone\'s own tunnel', () {
    NetGuard.decision.value = NetDecision.pause;
    expect(GuardedHttp.proxyFor(Uri.parse('https://i.redd.it/a.jpg')), GuardedHttp.blockedProxy);
    expect(GuardedHttp.proxyFor(Uri.parse('$own/r/pics/new')), 'DIRECT');
  });

  test('server status: tunnel down, and tunnel up with Reddit answering', () async {
    RedlibConfig.preferred.value = own;
    ServerStatus.gap = Duration.zero;
    addTearDown(() => ServerStatus.gap = const Duration(seconds: 1));
    final name = ServerStatus.names.firstWhere((n) => n.startsWith('Your Redlib'));
    expect(ServerStatus.names.where((n) => n.startsWith('Redlib ·')), isEmpty, reason: 'only your own is used');

    Future<String> detail() async {
      var d = '';
      await ServerStatus.run((i, c) {
        if (c.name == name) d = c.detail;
      });
      return d;
    }

    ServerStatus.get = (u, h) async {
      if (u.host == '127.0.0.1') throw http.ClientException('Connection reset', u);
      return http.Response('{}', 200);
    };
    expect(await detail(), startsWith('Secure path not connected'));

    ServerStatus.get = (u, h) async => u.host == '127.0.0.1' ? http.Response(u.path == '/settings' ? 'ok' : page, 200) : http.Response('{}', 200);
    expect(await detail(), startsWith('Works · 2 posts'));
  });
}
