import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:hobee/models.dart';
import 'package:hobee/public_sources.dart';

/// One post as Redlib writes it (names made up). [cls]: the post div's classes after "post".
String post(String id, String cls, String media) => '''
<div class="post$cls" id="$id">
  <p class="post_header"><a class="post_subreddit" href="/r/sample_sub_a">r/sample_sub_a</a>
  <a class="post_author " href="/u/sample_user_a">u/sample_user_a</a>
  <span class="created" title="Dec 18 2026, 10:00:00 UTC">1d ago</span></p>
  <h2 class="post_title"><a href="/r/sample_sub_a/search?q=flair_name%3A%22Flair%22&restrict_sr=on">Flair</a>
  <a href="/r/sample_sub_a/comments/$id/a_title/">A title</a></h2>
  <div class="post_media_content">$media</div>
  <div class="post_body post_preview"></div>
  <div class="post_score" title="5">5</div>
  <div class="post_footer"></div>
</div>''';

void main() {
  test('NSFW (blurred) posts, media inside their own divs, and RedGIFs videos are read', () {
    final html = [
      post('aaa111', ' post_blurred', '<a href="/img/pic1.jpeg" class="post_media_image short"><img alt="Post image" src="/img/pic1.jpeg"/></a>'),
      post('bbb222', ' stickied post_blurred',
          '<video class="post_media_video short" src="/redgifs/SampleGifName" poster="/preview/external-pre/still.jpg?width=640"></video>'),
      post('ccc333', '', '<a href="/img/pic3.png" class="post_media_image short"><img alt="Post image" src="/img/pic3.png"/></a>'),
    ].join('\n');
    final p = Redlib.parse('https://redlib.example', html, '');
    expect(p.rows.map((r) => r['id']), ['aaa111', 'bbb222', 'ccc333']);
    expect(p.rows[0]['permalink'], '/r/sample_sub_a/comments/aaa111/a_title/', reason: 'the title link, not the flair link');
    expect(p.rows[0]['title'], 'A title');
    expect(p.rows[0]['url'], 'https://i.redd.it/pic1.jpeg');
    expect(p.rows[1]['stickied'], isTrue);
    expect(p.rows[1]['url'], 'https://www.redgifs.com/watch/samplegifname');
    expect(p.rows[0]['stickied'], isNull);

    final posts = p.rows.map(Post.fromJson).whereType<Post>().toList();
    expect(posts, hasLength(3));
    expect(posts.every((x) => x.media.isNotEmpty), isTrue);
    expect(posts[1].media.first.type, MediaType.video);
  });

  test('keeps the size Redlib gives each picture, video and gallery thumbnail, so tiles keep their shape', () {
    // As Redlib's template writes them (templates/utils.html, card layout).
    final html = [
      post('ddd444', '', '''<a href="/img/tall.jpeg" class="post_media_image short" >
			<svg
				width="1080px"
				height="1350px"
				xmlns="http://www.w3.org/2000/svg">
					<image width="100%" height="100%" href="/img/tall.jpeg"/>
					<desc><img loading="lazy" alt="Post image" src="/img/tall.jpeg"/></desc>
			</svg></a>'''),
      post('eee555', '', '<video class="post_media_video short" src="/vid/abc123/720.mp4" width="720" height="1280" '
          'poster="/preview/pre/still.jpg?width=640" preload="none" controls><a href=/vid/abc123/720.mp4>Video</a></video>'),
      post('fff666', '', '''<a class="post_thumbnail" href="/r/sample_sub_a/comments/fff666/a_title/" rel="nofollow">
		<div style="max-width:140px;max-height:140px;">
			<svg width="140px" height="70px" xmlns="http://www.w3.org/2000/svg">
				<image width="100%" height="100%" href="/thumb/x/wide.jpg"/><desc><img loading="lazy" alt="Thumbnail" src="/thumb/x/wide.jpg"/></desc>
			</svg></div><span>gallery</span></a>'''),
      post('ggg777', '', '<a href="/img/nosize.jpeg" class="post_media_image" ><img width="100%" height="100%" loading="lazy" '
          'alt="Post image" src="/img/nosize.jpeg"/></a>'),
      post('hhh888', '', '<a class="post_thumbnail no_thumbnail" href="/r/sample_sub_a/comments/hhh888/a_title/" rel="nofollow">'
          '<svg viewBox="0 0 100 106" width="140" height="53" xmlns="http://www.w3.org/2000/svg"><title>Thumbnail</title></svg>'
          '<span>gallery</span></a>'),
    ].join('\n');
    final rows = Redlib.parse('https://redlib.example', html, '').rows;
    expect(rows.last['preview'], isNull, reason: 'Redlib\'s link-icon placeholder is no picture size');
    final posts = rows.take(4).map(Post.fromJson).whereType<Post>().toList();
    expect(posts, hasLength(4));
    expect(posts[0].media.first.aspect, closeTo(1080 / 1350, 1e-9));
    expect(posts[1].media.first.type, MediaType.video);
    expect(posts[1].media.first.aspect, closeTo(720 / 1280, 1e-9));
    expect(posts[2].media.first.aspect, isNull, reason: 'a thumbnail\'s size is a crop\'s, not the picture\'s: measured instead');
    expect(posts[3].media.first.aspect, isNull, reason: 'no size given: square, as before');
  });

  test('videos a newer Redlib gives as one packaged file are videos, by their lasting address', () {
    // Nachtalb/redlib, templates/utils.html and src/utils.rs (format_url).
    String video(String src) => '<video class="post_media_video short" src="$src" width="1920" height="1080" '
        'style="--w: 1920; --h: 1080" poster="/preview/external-pre/still.png?width=640&#38;s=x" preload="none" controls ><a href=$src>Video</a></video>';
    final html = [
      post('mmm333', '', video('/packaged/abc123/muxed-high.mp4?m=DASHPlaylist.mpd&#38;v=1&#38;e=1793271600&#38;s=x')),
      post('nnn444', '', video('/packaged-external/t3_nnn444/3p/streamable/y/video.mp4?v=1&#38;s=x')),
      post('ooo555', '', video('/vid/def456/CMAF/720.mp4')),
    ].join('\n');
    final media = [for (final r in Redlib.parse('https://redlib.example', html, '').rows) Post.fromJson(r)!.media.single];
    expect(media.map((m) => m.type), everyElement(MediaType.video));
    expect(media[0].url, startsWith('https://v.redd.it/abc123/'), reason: 'the packaged address expires');
    expect(media[0].hls, 'https://v.redd.it/abc123/HLSPlaylist.m3u8');
    expect(media[0].redditVideo, isTrue);
    expect(media[0].aspect, closeTo(1920 / 1080, 1e-9));
    expect(media[1].url, 'https://external-packaged-media.redd.it/t3_nnn444/3p/streamable/y/video.mp4?v=1&s=x');
    expect(media[2].url, startsWith('https://v.redd.it/def456/'));
  });

  test('keeps Redlib\'s 18+ mark, so "Hide 18+ posts" works on posts read through Redlib', () {
    final media = '<a href="/img/pic1.jpeg" class="post_media_image short"><img alt="Post image" src="/img/pic1.jpeg"/></a>';
    final html = [
      post('iii999', '', media).replaceFirst('A title</a></h2>', 'A title</a> <small class="nsfw">NSFW</small></h2>'),
      post('jjj000', ' post_blurred', media),
      post('kkk111', '', media),
    ].join('\n');
    final rows = Redlib.parse('https://redlib.example', html, '').rows;
    expect([for (final r in rows) r['over_18'] == true], [true, true, false]);
  });

  test('a gallery shows its real first picture, not the square crop Redlib lists it with', () {
    final html = post('lll222', '', '<a class="post_thumbnail" href="/r/sample_sub_a/comments/lll222/a_title/" rel="nofollow">'
        '<div style="max-width:140px;max-height:140px;"><img width="100%" height="100%" loading="lazy" alt="Thumbnail" '
        'src="/preview/pre/abc123def.jpeg?width=140&#38;height=140&#38;crop=1%3A1%2Csmart&#38;auto=webp&#38;s=x"/></div>'
        '<span>gallery</span></a>');
    final row = Redlib.parse('https://redlib.example', html, '').rows.single;
    expect(row['url'], 'https://www.reddit.com/gallery/lll222');
    expect(row['thumbnail'], 'https://i.redd.it/abc123def.jpeg');
    final media = Post.fromJson(row)!.media;
    expect(media.first.thumb, 'https://i.redd.it/abc123def.jpeg', reason: 'the tile loads and measures the real picture');
  });

  test('Redlib pages are read as UTF-8, so emoji in titles come through', () {
    final r = http.Response.bytes(utf8.encode('Torinda \u{1F338}'), 200, headers: {'content-type': 'text/html'});
    expect(r.body, isNot('Torinda \u{1F338}'), reason: 'what the http package does without a charset');
    expect(replyText(r), 'Torinda \u{1F338}');
  });

  test('the request carries Redlib\'s own settings: NSFW shown, unblurred', () {
    expect(Redlib.prefs, contains('show_nsfw=on'));
    expect(Redlib.prefs, contains('blur_nsfw=off'));
  });
}
