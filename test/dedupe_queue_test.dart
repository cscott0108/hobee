import 'dart:async';
import 'package:flutter_test/flutter_test.dart';
import 'package:hobee/dedupe.dart';
import 'package:hobee/models.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

Post _post(String id) {
  final m = MediaItem(MediaType.image, 'https://i.redd.it/$id.jpg', 'https://thumbs.example/q$id.jpg');
  return Post(id, 't', 's', 'a', '/p', 0, [m], const {});
}

void main() {
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  test('switching pages drops the pictures still waiting for a duplicate check', () async {
    final hold = Completer<http.Response>();
    Dedupe.client = () => MockClient((_) => hold.future); // the first two stay "being hashed"
    Dedupe.collapse([for (var i = 0; i < 10; i++) _post('$i')]);
    await Future<void>.delayed(const Duration(milliseconds: 10));
    final (running, queued, _, _) = Dedupe.work;
    expect(running, 2);
    expect(queued, 8);
    Dedupe.dropQueued();
    expect(Dedupe.work.$2, 0, reason: "the old page's queue is gone");
    expect(Dedupe.work.$1, 2, reason: 'the ones being hashed finish');
    Dedupe.collapse([_post('3')]);
    expect(Dedupe.work.$2, 1, reason: 'a dropped picture can be queued again by the next page');
    hold.complete(http.Response('no', 404));
    Dedupe.client = http.Client.new;
  });

  test('nothing new is hashed while the grid scrolls; it goes on once it is still', () async {
    Dedupe.dropQueued();
    for (var i = 0; i < 50 && Dedupe.work.$1 > 0; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20)); // the test before this one
    }
    final settle = Dedupe.settle;
    Dedupe.settle = const Duration(milliseconds: 300);
    var asked = 0;
    Dedupe.client = () => MockClient((_) async {
          asked++;
          return http.Response('no', 404);
        });
    addTearDown(() {
      Dedupe.settle = settle;
      Dedupe.client = http.Client.new;
    });
    Dedupe.scrolled();
    Dedupe.collapse([for (var i = 0; i < 4; i++) _post('scroll$i')]);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(asked, 0);
    expect(Dedupe.work.$2, 4, reason: 'still waiting');
    for (var i = 0; i < 100 && (Dedupe.work.$1 > 0 || Dedupe.work.$2 > 0); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(asked, 4);
  });

  test('a big hash queue regroups the grid less often, and the last picture regroups at once', () async {
    expect(Dedupe.regroupEvery(5), const Duration(seconds: 2));
    expect(Dedupe.regroupEvery(500), const Duration(seconds: 8), reason: 'a whole-feed redraw every 2 s made scrolling stutter');
    Dedupe.dropQueued();
    Dedupe.client = () => MockClient((_) async => http.Response('no', 404));
    var bumps = 0;
    void count() => bumps++;
    Dedupe.version.addListener(count);
    Dedupe.collapse([_post('last1'), _post('last2')]);
    for (var i = 0; i < 50 && bumps == 0; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(bumps, greaterThan(0), reason: "the queue's end doesn't wait for the timer");
    Dedupe.version.removeListener(count);
    Dedupe.client = http.Client.new;
  });
}
