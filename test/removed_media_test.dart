import 'package:flutter_test/flutter_test.dart';
import 'package:hobee/archive.dart';
import 'package:hobee/db.dart';
import 'package:hobee/models.dart';
import 'package:hobee/removed_media.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

Post post(String id, {String author = 'someone', String self = ''}) => Post.fromJson({
      'id': id, 'title': 't', 'subreddit': 's', 'author': author, 'permalink': '/p', 'created_utc': 1,
      'url': 'https://i.redd.it/$id.jpg', 'post_hint': 'image', 'selftext': self,
    })!;

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });
  setUp(() async {
    await (await Db.db).delete('media_gone');
    RemovedMedia.debugReset();
    MediaCheck.reset();
  });

  test('only a post Reddit marks removed moves to text, and it stays there after a restart', () async {
    final live = post('live1');
    final gone = post('rem1', author: '[deleted]', self: '[deleted]');
    RemovedMedia.refused(live);
    RemovedMedia.refused(gone);
    expect(RemovedMedia.has('live1'), isFalse, reason: 'a live post refusing may just be a blocked host');
    expect(RemovedMedia.has('rem1'), isTrue);
    expect(RemovedMedia.shown(gone).media, isEmpty, reason: 'shown as a text post');
    expect(RemovedMedia.shown(live).media, isNotEmpty);
    await Future.delayed(const Duration(milliseconds: 100)); // the row is written in the background
    RemovedMedia.debugReset();
    await RemovedMedia.load();
    expect(RemovedMedia.has('rem1'), isTrue);
  });

  test('a dead video: removed post to text, live post gone and to text only when deleted (not on a 403)', () {
    RemovedMedia.dead(post('live2'), 403);
    expect(MediaCheck.gone.value, isEmpty);
    expect(RemovedMedia.has('live2'), isFalse, reason: 'a 403 may just be a blocked host');
    RemovedMedia.dead(post('live3'), 410);
    expect(MediaCheck.gone.value, {'live3'});
    expect(RemovedMedia.has('live3'), isTrue);
    RemovedMedia.dead(post('rem2', self: '[removed]'), 403);
    expect(RemovedMedia.has('rem2'), isTrue);
  });

  test('moved by hand works on any post, is saved, and restore puts it back', () async {
    final live = post('live9');
    RemovedMedia.manual(live);
    expect(RemovedMedia.shown(live).media, isEmpty);
    await Future.delayed(const Duration(milliseconds: 100));
    RemovedMedia.debugReset();
    await RemovedMedia.load();
    expect(RemovedMedia.has('live9'), isTrue);
    RemovedMedia.restore('live9');
    expect(RemovedMedia.shown(live).media, isNotEmpty);
    await Future.delayed(const Duration(milliseconds: 100));
    RemovedMedia.debugReset();
    await RemovedMedia.load();
    expect(RemovedMedia.has('live9'), isFalse);
  });

  test('found while scrolled down: saved at once, but the tile stays until release; your own moves apply at once', () async {
    var away = true;
    RemovedMedia.holdAuto = () => away;
    final gone = post('rem5', self: '[deleted]');
    RemovedMedia.refused(gone);
    expect(RemovedMedia.has('rem5'), isTrue, reason: 'the menu already offers Restore');
    expect(RemovedMedia.shown(gone).media, isNotEmpty, reason: 'the grid does not shift while you look at it');
    final mine = post('live7');
    RemovedMedia.manual(mine);
    expect(RemovedMedia.shown(mine).media, isEmpty);
    away = false;
    RemovedMedia.release();
    expect(RemovedMedia.shown(gone).media, isEmpty);
    await Future.delayed(const Duration(milliseconds: 100));
    RemovedMedia.debugReset();
    await RemovedMedia.load();
    expect(RemovedMedia.has('rem5'), isTrue);
  });

  test('a picture deleted everywhere moves its post to text even when Reddit does not mark it removed', () {
    final p = post('spam1');
    RemovedMedia.deleted(p);
    expect(MediaCheck.gone.value, {'spam1'});
    expect(RemovedMedia.shown(p).media, isEmpty, reason: 'no broken tile left in the grid');
    RemovedMedia.restore('spam1');
    expect(RemovedMedia.shown(p).media, isNotEmpty, reason: 'Restore media still brings it back');
  });
}
