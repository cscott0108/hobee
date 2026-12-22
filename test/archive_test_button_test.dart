import 'dart:async';
import 'package:flutter_test/flutter_test.dart';
import 'package:hobee/archive.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  final now = DateTime.utc(2026, 12, 22, 12);
  final newest = now.subtract(const Duration(days: 5)).millisecondsSinceEpoch ~/ 1000;
  final post = '{"data":[{"id":"abc","created_utc":$newest}]}';

  tearDown(() {
    Archive.testTimeout = const Duration(seconds: 30);
    Archive.pacing = true;
  });

  test('an archive that never answers shows "no answer" and the other one still reports', () async {
    Archive.pacing = false;
    Archive.testTimeout = const Duration(milliseconds: 300);
    final lines = await http.runWithClient(
        () => Archive.test(now: now),
        () => MockClient((r) async {
              if (r.url.host == 'api.pullpush.io') return Completer<http.Response>().future; // never answers
              return http.Response(post, 200);
            })).timeout(const Duration(seconds: 5));
    expect(lines, hasLength(3));
    expect(lines[0], 'PullPush: no answer in 0 s');
    expect(lines[1], startsWith('Arctic Shift: OK (HTTP 200, 1 posts'));
    expect(lines[2], 'Arctic Shift newest post: 5.0 days behind');
  });

  test('the test is not held by a paused request queue', () async {
    Archive.pacing = true;
    final served429 = Completer<void>();
    final lines = await http.runWithClient(() async {
      // Another request gets "slow down, try in 60 s": every queued request to that host now waits.
      Archive.userPosts('sample_user_queue').ignore();
      await served429.future;
      await Future<void>.delayed(const Duration(milliseconds: 50));
      return Archive.test(now: now);
    }, () => MockClient((r) async {
          if (!served429.isCompleted && r.url.queryParameters['author'] == 'sample_user_queue') {
            served429.complete();
            return http.Response('{"error":"slow"}', 429, headers: {'x-ratelimit-reset': '60'});
          }
          return http.Response(post, 200);
        })).timeout(const Duration(seconds: 10));
    expect(lines[0], startsWith('PullPush: OK'));
    expect(lines[1], startsWith('Arctic Shift: OK'));
  });

  test('how far behind, in words', () {
    expect(Archive.behindText(const Duration(minutes: 20)), 'up to date (20 min old)');
    expect(Archive.behindText(const Duration(hours: 30)), '30 h behind');
    expect(Archive.behindText(const Duration(days: 5, hours: 2)), '5.1 days behind');
    expect(Archive.behindText(const Duration(minutes: -5)), 'up to date (0 min old)');
  });
}
