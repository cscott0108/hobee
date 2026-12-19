import 'package:flutter_test/flutter_test.dart';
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

  test('the request carries Redlib\'s own settings: NSFW shown, unblurred', () {
    expect(Redlib.prefs, contains('show_nsfw=on'));
    expect(Redlib.prefs, contains('blur_nsfw=off'));
  });
}
