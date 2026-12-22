import 'package:flutter_test/flutter_test.dart';
import 'package:hobee/db.dart';
import 'package:hobee/gallery_fill.dart';
import 'package:hobee/models.dart';
import 'package:hobee/public_sources.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// A gallery as a Redlib listing gives it: the gallery link and only its first picture.
Post thin(String id) => Post.fromJson({
      'id': id, 'title': 'a title', 'subreddit': 'sample_sub_a', 'author': 'sample_user_a',
      'permalink': '/r/sample_sub_a/comments/$id/a_title/', 'created_utc': 1000,
      'url': 'https://www.reddit.com/gallery/$id', 'is_gallery': true, 'thumbnail': 'https://i.redd.it/aaaaaaaa11.jpeg',
    })!;

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    RedlibConfig.enabled.value = true;
    await (await Db.db).delete('posts');
    GalleryFill.debugReset();
  });

  test('a Redlib post page lists its gallery pictures in order', () {
    const html = '<div class="post"><div class="gallery"> <figure> <a href="/img/aaaaaaaa11.jpeg" ><img src="/img/aaaaaaaa11.jpeg"/></a>'
        '<figcaption><p></p></figcaption> </figure><figure> <a href="/img/bbbbbbbb22.png" ><img src="/img/bbbbbbbb22.png"/></a>'
        '<figcaption><p></p></figcaption></figure> </div></div>';
    expect(Redlib.galleryPictures('https://redlib.example', html), ['https://i.redd.it/aaaaaaaa11.jpeg', 'https://i.redd.it/bbbbbbbb22.png']);
    expect(Redlib.galleryPictures('https://redlib.example', '<div class="post">no gallery</div>'), isEmpty);
  });

  test('one read fills the gallery in Following, subreddit and user pages', () async {
    expect(thin('g1').media, hasLength(1));
    for (final src in ['fol:1', 'sr:sample_sub_a', 'deep:sample_user_a']) {
      await Db.savePosts(src, [thin('g1')]);
    }
    final asked = <String>[];
    GalleryFill.read = (perm) async {
      asked.add(perm);
      return ['https://i.redd.it/aaaaaaaa11.jpeg', 'https://i.redd.it/bbbbbbbb22.jpeg', 'https://i.redd.it/cccccccc33.jpeg'];
    };
    final shown = <Post?>[];
    void note() => shown.add(GalleryFill.filled.value);
    GalleryFill.filled.addListener(note);
    addTearDown(() => GalleryFill.filled.removeListener(note));

    GalleryFill.want(thin('g1'));
    GalleryFill.want(thin('g1')); // shown again while reading: asked once
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(asked, ['/r/sample_sub_a/comments/g1/']);
    expect(shown.single!.media.map((m) => m.url), [
      'https://i.redd.it/aaaaaaaa11.jpg', 'https://i.redd.it/bbbbbbbb22.jpg', 'https://i.redd.it/cccccccc33.jpg',
    ]);
    for (final src in ['fol:1', 'sr:sample_sub_a', 'deep:sample_user_a']) {
      final p = (await Db.load(src)).single;
      expect(p.media, hasLength(3), reason: src);
      expect(GalleryFill.needs(p), isFalse);
    }

    // Filled already: not read again.
    GalleryFill.want(thin('g1'));
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(asked, hasLength(1));
  });

  test('a failed read is tried again later, not on every frame', () async {
    var n = 0;
    GalleryFill.read = (perm) async {
      n++;
      throw PublicFail('network error', 'offline');
    };
    GalleryFill.want(thin('g2'));
    await Future<void>.delayed(const Duration(milliseconds: 50));
    GalleryFill.want(thin('g2'));
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(n, 1);
    GalleryFill.retryAfter = Duration.zero;
    addTearDown(() => GalleryFill.retryAfter = const Duration(minutes: 5));
    GalleryFill.want(thin('g2'));
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(n, 2);
  });

  test('a gallery saved again from a listing keeps the pictures it already had', () async {
    await Db.savePosts('fol:1', [thin('g3')]);
    GalleryFill.read = (perm) async => ['https://i.redd.it/aaaaaaaa11.jpeg', 'https://i.redd.it/bbbbbbbb22.jpeg'];
    await GalleryFill.fill(thin('g3'));
    await Db.savePosts('fol:1', [thin('g3')]); // the next Redlib pass reads it again
    expect((await Db.load('fol:1')).single.media, hasLength(2));
  });
}
