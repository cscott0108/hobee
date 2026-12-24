import 'package:flutter_test/flutter_test.dart';
import 'package:hobee/db.dart';
import 'package:hobee/gallery.dart';
import 'package:hobee/models.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

Post post(String id, int t) => Post.fromJson({
      'id': id, 'title': 't', 'subreddit': 'sample_sub', 'author': 'sample_user', 'permalink': '/p', 'created_utc': t,
      'url': 'https://i.redd.it/$id.jpg', 'post_hint': 'image',
    })!;

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    SharedPreferences.setMockInitialValues({});
  });

  setUp(() async => (await Db.db).delete('posts'));

  test('the pill counts only posts newer than the newest shown, not older ones filled in meanwhile', () async {
    // Shown when you scrolled down: posts from 1000 to 2000.
    await Db.savePosts('fol:1', [post('a', 1000), post('b', 1500), post('c', 2000)]);
    // The refresh then saves 2 newer posts and 5 older ones (filling back).
    await Db.savePosts('fol:1', [
      post('n1', 2100), post('n2', 2200),
      for (var i = 0; i < 5; i++) post('old$i', 500 + i),
    ]);
    expect(await Db.count('fol:1'), 10, reason: 'the old count said 7 new');
    expect(await Db.countNewer('fol:1', 2000), 2);
    expect(heldCount(await Db.load('fol:1'), {'a', 'b', 'c'}, 1000), 2);
    expect(await Db.countNewer('fol:2', 0), 0, reason: 'other feeds are not counted');
  });

  test('posts filling a gap below the newest one shown count too (they go in near the top)', () async {
    // Shown when you scrolled down: a fresh post at the top (5000) over posts 9 hours older.
    await Db.savePosts('fol:1', [post('a', 1000), post('b', 1500), post('top', 5000)]);
    final keep = {'a', 'b', 'top'};
    // The Redlib pass then fills the gap: 4 posts between 1500 and 5000, 1 newer, 2 older than all shown.
    await Db.savePosts('fol:1', [
      for (var i = 0; i < 4; i++) post('gap$i', 2000 + i),
      post('new', 5100),
      post('old0', 500), post('old1', 600),
    ]);
    expect(heldCount(await Db.load('fol:1'), keep, 1000), 5, reason: 'the old count said 1');
    expect(await Db.countSince('fol:1', 1000) - keep.length, 5, reason: 'the database count agrees');
    expect(atTop, lessThanOrEqualTo(40), reason: 'a little way down already holds and counts');
  });
}
