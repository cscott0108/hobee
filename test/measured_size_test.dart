import 'package:flutter_test/flutter_test.dart';
import 'package:hobee/db.dart';
import 'package:hobee/media_sizes.dart';
import 'package:hobee/models.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// A picture post; [w] x [h] its size as an archive gives it, none as Redlib gives it.
Post post(String id, {int? w, int? h}) => Post.fromJson({
      'id': id, 'title': 't', 'subreddit': 'sample_sub_a', 'author': 'sample_user_a', 'permalink': '/p', 'created_utc': 1700000000,
      'url': 'https://i.redd.it/$id.jpg', 'post_hint': 'image', 'thumbnail': 'https://i.redd.it/$id.jpg',
      if (w != null)
        'preview': {
          'images': [
            {'source': {'url': 'https://i.redd.it/$id.jpg', 'width': w, 'height': h}, 'resolutions': []}
          ]
        },
    })!;

Future<double?> savedAspect(String source, String id) async =>
    (await Db.load(source)).firstWhere((p) => p.id == id).media.single.aspect;

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() async {
    await (await Db.db).delete('posts');
    MediaSizes.debugReset();
  });

  test('setMediaSize gives a post a size, but never replaces one it has', () {
    final d = post('a').raw;
    expect(setMediaSize(d, 800, 1200), isTrue);
    expect(Post.fromJson(d)!.media.single.aspect, closeTo(800 / 1200, 1e-9));
    expect(setMediaSize(d, 100, 100), isFalse);
    expect(Post.fromJson(d)!.media.single.aspect, closeTo(800 / 1200, 1e-9));
  });

  test('a copy without a size keeps the size of the copy it replaces', () async {
    await Db.savePosts('src', [post('a', w: 1080, h: 1350), post('b', w: 1000, h: 500)]);
    await Db.savePosts('src', [post('a'), post('c')]); // as Redlib reads them: no size
    expect(await savedAspect('src', 'a'), closeTo(1080 / 1350, 1e-9));
    expect(await savedAspect('src', 'b'), closeTo(2, 1e-9));
    expect(await savedAspect('src', 'c'), isNull, reason: 'nothing to keep');
    await Db.savePosts('src', [post('a', w: 500, h: 500)]);
    expect(await savedAspect('src', 'a'), closeTo(1, 1e-9), reason: 'a copy with its own size still replaces');
  });

  test('a picture without a size is measured once, shapes its tile, and is saved into every copy', () async {
    await Db.savePosts('src', [post('a')]);
    await Db.savePosts('other', [post('a')]);
    final asked = <String>[];
    MediaSizes.measure = (url) async {
      asked.add(url);
      return (360, 480);
    };
    var bumps = 0;
    void bump() => bumps++;
    MediaSizes.version.addListener(bump);
    addTearDown(() => MediaSizes.version.removeListener(bump));

    final p = post('a');
    MediaSizes.want(p, p.media.single);
    MediaSizes.want(p, p.media.single);
    await Future<void>.delayed(const Duration(milliseconds: 600));
    expect(asked, hasLength(1), reason: 'measured once');
    expect(MediaSizes.aspect(p.media.single), closeTo(0.75, 1e-9));
    expect(bumps, 1, reason: 'the grid lays out again');
    expect(await savedAspect('src', 'a'), isNull, reason: 'saved in batches, not one write per picture');
    await MediaSizes.flush();
    expect(await savedAspect('src', 'a'), closeTo(0.75, 1e-9));
    expect(await savedAspect('other', 'a'), closeTo(0.75, 1e-9));

    // A picture whose size is known isn't measured.
    final q = post('b', w: 10, h: 20);
    MediaSizes.want(q, q.media.single);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(asked, hasLength(1));
  });

  test('a post\'s copies are found by id through an index, not by reading every saved post', () async {
    final d = await Db.db;
    final plan = await d.rawQuery('EXPLAIN QUERY PLAN SELECT source, json FROM posts WHERE id=?', ['a']);
    expect(plan.map((r) => '${r['detail']}').join(' '), contains('idx_posts_id'));
  });

  test('sizes measured together are saved in one go', () async {
    await Db.savePosts('src', [post('a'), post('b')]);
    await Db.setPostSizes({'a': (100, 200), 'b': (300, 100)});
    expect(await savedAspect('src', 'a'), closeTo(0.5, 1e-9));
    expect(await savedAspect('src', 'b'), closeTo(3, 1e-9));
  });
}
