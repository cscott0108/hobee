import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:hobee/download.dart';
import 'package:hobee/models.dart';

void main() {
  late Directory tmp;
  late Map<String, http.Response> web;
  late List<String> asked;

  setUp(() async {
    originalQuality.value = true;
    tmp = await Directory.systemTemp.createTemp('hobees_dl');
    Downloader.tempDir = () async => tmp;
    web = {};
    asked = [];
    Downloader.client = () => MockClient((r) async {
          asked.add(r.url.toString());
          expect(r.followRedirects, isFalse, reason: 'redirects are followed by hand');
          return web[r.url.toString()] ?? http.Response('', 404);
        });
  });
  tearDown(() => tmp.delete(recursive: true));

  http.Response bytes(String s) => http.Response(s, 200, headers: {'content-type': 'image/png'});
  http.Response moved(String to) => http.Response('', 302, headers: {'location': to});

  test("imgur's removed placeholder is never saved", () async {
    web['https://i.imgur.com/abc.jpg'] = moved('https://i.imgur.com/removed.png');
    web['https://i.imgur.com/removed.png'] = bytes('PLACEHOLDER');
    await expectLater(Downloader.prepare(MediaItem(MediaType.image, 'https://i.imgur.com/abc.jpg', 't')), throwsA(isA<MediaRemoved>()));
    expect(asked, isNot(contains('https://i.imgur.com/removed.png')));
  });

  test('removed at the host but the Reddit preview still has it: the preview is saved', () async {
    web['https://i.imgur.com/abc.jpg'] = moved('https://i.imgur.com/removed.png');
    web['https://preview.redd.it/abc.jpg'] = bytes('PREVIEW');
    final (f, _, _, _) = await Downloader.prepare(
        MediaItem(MediaType.image, 'https://i.imgur.com/abc.jpg', 't', preview: 'https://preview.redd.it/abc.jpg'));
    expect(await f.readAsString(), 'PREVIEW');
  });

  test('gone everywhere (404s) says removed, so the thumbnail can be offered', () async {
    await expectLater(
        Downloader.prepare(MediaItem(MediaType.image, 'https://i.redd.it/x.jpg', 't', preview: 'https://preview.redd.it/x.jpg')),
        throwsA(isA<MediaRemoved>()));
  });

  test('a real picture still downloads, ordinary redirects included', () async {
    web['https://i.redd.it/a.jpg'] = bytes('REAL');
    final (f, _, _, _) = await Downloader.prepare(MediaItem(MediaType.image, 'https://i.redd.it/a.jpg', 't'));
    expect(await f.readAsString(), 'REAL');
    web['https://imgur.com/b.jpg'] = moved('https://i.imgur.com/b.jpg');
    web['https://i.imgur.com/b.jpg'] = bytes('REAL2');
    final (g, _, _, _) = await Downloader.prepare(MediaItem(MediaType.image, 'https://imgur.com/b.jpg', 't'));
    expect(await g.readAsString(), 'REAL2');
  });

  group('v.redd.it videos', () {
    // As Reddit serves them: a newer video's files are CMAF_*, an older one's DASH_*; the other name answers 403.
    const v = 'https://v.redd.it/abc123';
    const master = '#EXTM3U\n'
        '#EXT-X-MEDIA:URI="CMAF_AUDIO_64.m3u8",TYPE=AUDIO,GROUP-ID="6"\n'
        '#EXT-X-MEDIA:URI="CMAF_AUDIO_128.m3u8",TYPE=AUDIO,GROUP-ID="5"\n'
        '#EXT-X-STREAM-INF:BANDWIDTH=348992,RESOLUTION=220x392,AUDIO="5"\nCMAF_220.m3u8\n'
        '#EXT-X-STREAM-INF:BANDWIDTH=1871680,RESOLUTION=720x1280,AUDIO="5"\nCMAF_720.m3u8\n'
        '#EXT-X-STREAM-INF:BANDWIDTH=1806314,RESOLUTION=720x1280,AUDIO="6"\nCMAF_720.m3u8\n';

    Future<String> save(String url, {bool reddit = true}) => http.runWithClient(() async {
          final (f, _, _, video) = await Downloader.prepare(MediaItem(MediaType.video, url, 't', redditVideo: reddit));
          expect(video, isTrue);
          return f.readAsString();
        }, () => MockClient((r) async => web[r.url.toString()] ?? http.Response('', 403)));

    setUp(() => Downloader.client = () => MockClient((r) async {
          asked.add(r.url.toString());
          return web[r.url.toString()] ?? http.Response('', 403);
        }));

    test('no DASH playlist: the file comes from the playlist that playing uses', () async {
      web['$v/HLSPlaylist.m3u8'] = http.Response(master, 200);
      web['$v/CMAF_720.mp4'] = bytes('NEW');
      expect(await save('$v/DASH_720.mp4'), 'NEW');
      expect(asked.first, '$v/CMAF_720.mp4');
      expect(asked, contains('$v/CMAF_AUDIO_128.mp4'), reason: 'its sound too');
      expect(await save('$v/DASH_720.mp4', reddit: false), 'NEW');
    });

    test('no playlist at all: both names are tried', () async {
      web['$v/CMAF_480.mp4'] = bytes('GUESSED');
      expect(await save('$v/DASH_720.mp4'), 'GUESSED');
    });

    test('nothing served: the error says so', () async {
      await expectLater(save('$v/DASH_720.mp4'), throwsA(predicate((e) => '$e'.contains('HTTP 403'))));
    });

    test('an older video\'s HLS names map to its DASH files', () {
      expect(hlsFiles('#EXT-X-MEDIA:URI="HLS_AUDIO_128.m3u8"\nHLS_220.m3u8\nHLS_720.m3u8\n', v), ['$v/DASH_720.mp4', '$v/DASH_220.mp4']);
      expect(hlsFiles('#EXT-X-MEDIA:URI="HLS_AUDIO_128.m3u8"\nHLS_720.m3u8\n', v, audio: true), ['$v/DASH_AUDIO_128.mp4']);
    });
  });

  test('a refused request (403) is an error, not "removed"', () async {
    web['https://i.redd.it/a.jpg'] = http.Response('', 403);
    await expectLater(Downloader.prepare(MediaItem(MediaType.image, 'https://i.redd.it/a.jpg', 't')),
        throwsA(isNot(isA<MediaRemoved>())));
  });
}
