import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:hobee/updater.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

Map<String, dynamic> release(String tag, {String url = 'https://github.com/cscott0108/hobee/releases/download/build-4400/hobees-1.6.7-4400.apk'}) => {
      'tag_name': tag,
      'name': 'Hobees 1.6.7 (4400)',
      'body': '- Viewer: loading ahead is a setting',
      'assets': [
        {'name': 'hobees-1.6.7-4400.apk', 'browser_download_url': url, 'size': 1234},
      ],
    };

void main() {
  test('a release is read from GitHub\'s answer', () {
    final r = Release.fromJson(release('build-4400'))!;
    expect(r.build, 4400);
    expect(r.size, 1234);
    expect(r.newer, isTrue, reason: 'test builds have no build number, so any release is newer');
    expect(Release.fromJson(release('v1.0')), isNull, reason: 'not a Hobees CI build');
    expect(Release.fromJson(release('build-4400', url: 'https://example.com/x.apk')), isNull,
        reason: 'only APKs from the Hobees repository');
  });

  test('latest asks GitHub once and handles no releases', () async {
    final asked = <Uri>[];
    Updater.client = () => MockClient((r) async {
          asked.add(r.url);
          return http.Response(jsonEncode(release('build-4401')), 200);
        });
    expect((await Updater.latest())!.build, 4401);
    expect(asked.single.toString(), 'https://api.github.com/repos/cscott0108/hobee/releases/latest');
    Updater.client = () => MockClient((_) async => http.Response('{}', 404));
    expect(await Updater.latest(), isNull);
    Updater.client = http.Client.new;
  });

  test('the check on open waits until Hobees is unlocked and online, retries once, and offers each build once', () async {
    var ready = false, asks = 0, fail = true;
    final offered = <int>[];
    Updater.ready = () => ready;
    Updater.poll = const Duration(milliseconds: 5);
    Updater.retryAfter = const Duration(milliseconds: 5);
    Updater.offer = (r) => offered.add(r.build);
    Updater.client = () => MockClient((_) async {
          asks++;
          if (fail) {
            fail = false;
            return http.Response('busy', 503);
          }
          return http.Response(jsonEncode(release('build-4405')), 200);
        });
    Updater.resetChecks();
    final run = Updater.checkQuietly();
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(asks, 0, reason: 'locked or offline: nothing asked yet');
    ready = true;
    await run;
    expect(asks, 2, reason: 'GitHub was busy once, asked again');
    expect(offered, [4405]);
    await Updater.checkQuietly();
    expect(asks, 2, reason: 'coming back within 6 hours does not ask again');
    Updater.resetChecks(offered: false); // as if 6 hours had passed
    await Updater.checkQuietly();
    expect(offered, [4405], reason: 'the same build is offered once');
    Updater.client = http.Client.new;
  });
}
