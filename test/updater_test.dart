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
}
