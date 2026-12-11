import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hobee/dedupe.dart';
import 'package:hobee/download.dart';
import 'package:hobee/embeds.dart';
import 'package:hobee/models.dart';
import 'package:hobee/player.dart';
import 'package:hobee/video_poster.dart';

Post _post(String url, [Map<String, dynamic> extra = const {}]) => Post.fromJson({
      'id': 'x1', 'title': 'clip', 'subreddit': 'videos', 'author': 'a', 'permalink': '/r/videos/comments/x1/clip/',
      'created_utc': 1790000000, 'url': url, ...extra,
    })!;

void main() {
  final old = openExternal;
  tearDown(() => openExternal = old);

  test('YouTube links in all their shapes', () {
    for (final u in [
      'https://www.youtube.com/watch?v=dQw4w9WgXcQ',
      'https://m.youtube.com/watch?feature=share&v=dQw4w9WgXcQ',
      'https://youtu.be/dQw4w9WgXcQ?si=abc',
      'https://www.youtube.com/shorts/dQw4w9WgXcQ',
      'https://www.youtube.com/live/dQw4w9WgXcQ',
    ]) {
      expect(Embeds.external(u)?.url, 'https://www.youtube.com/watch?v=dQw4w9WgXcQ', reason: u);
    }
  });

  test('other sites; pages that are not one video, and what Hobees plays itself, are left alone', () {
    expect(Embeds.external('https://vimeo.com/123456')?.site, 'Vimeo');
    expect(Embeds.external('https://clips.twitch.tv/SomeClip')?.site, 'Twitch');
    expect(Embeds.external('https://www.twitch.tv/videos/123')?.site, 'Twitch');
    expect(Embeds.external('https://www.tiktok.com/@a/video/1')?.site, 'TikTok');
    expect(Embeds.external('https://vm.tiktok.com/ZM1/')?.site, 'TikTok');
    expect(Embeds.external('https://www.dailymotion.com/video/x8abc')?.site, 'Dailymotion');
    for (final u in ['https://v.redd.it/abc123', 'https://streamable.com/abc', 'https://www.youtube.com/channel/xyz', 'https://www.tiktok.com/@a', 'https://example.com']) {
      expect(Embeds.external(u), isNull, reason: u);
    }
  });

  test('the post gets one outside video, with Reddit\'s preview when it has one', () {
    final m = _post('https://youtu.be/dQw4w9WgXcQ').media.single;
    expect((m.type, m.site, m.thumb), (MediaType.video, 'YouTube', 'https://i.ytimg.com/vi/dQw4w9WgXcQ/hqdefault.jpg'));
    // Sized from the post JSON: still an outside video.
    final sized = _post('https://youtu.be/dQw4w9WgXcQ', {
      'preview': {'images': [{'source': {'url': 'https://external-preview.redd.it/p.jpg', 'width': 480, 'height': 360}, 'resolutions': []}]},
    }).media.single;
    expect((sized.external, sized.thumb, sized.width), (true, 'https://external-preview.redd.it/p.jpg', 480));
  });

  test('its web page is never downloaded, read for a frame or taken as proof the video is gone', () async {
    VideoPoster.debugReset();
    final asked = <String>[];
    VideoPoster.fetch = (u) async {
      asked.add(u);
      return null;
    };
    VideoPoster.probe = (u) async {
      asked.add(u);
      return 404;
    };
    final p = _post('https://youtu.be/dQw4w9WgXcQ');
    expect(await VideoPoster.of(p.media.single), isNull);
    expect(await VideoPoster.deadCode(p.media.single), isNull);
    expect(Dedupe.frameUrl(p), isNull);
    await expectLater(Downloader.save(p.media.single, p), throwsA(isA<ExternalVideo>()));
    expect(asked, isEmpty);
  });

  testWidgets('the viewer page opens it on its own site, and says when it cannot', (t) async {
    final opened = <Uri>[];
    var ok = true;
    openExternal = (u) async {
      opened.add(u);
      return ok;
    };
    final m = MediaItem(MediaType.video, 'https://vimeo.com/1', '', site: 'Vimeo');
    await t.pumpWidget(MaterialApp(home: Scaffold(body: ExternalVideoPage(item: m))));
    await t.tap(find.text('Watch on Vimeo'));
    await t.pump();
    expect(opened, [Uri.parse('https://vimeo.com/1')]);
    ok = false;
    await t.tap(find.byKey(const Key('external-open')));
    await t.pump();
    expect(find.text('Could not open Vimeo'), findsOneWidget);
  });
}
