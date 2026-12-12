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
}
