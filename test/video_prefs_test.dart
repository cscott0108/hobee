import 'package:flutter_test/flutter_test.dart';
import 'package:hobee/embeds.dart';
import 'package:hobee/player.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  test('start paused and mix audio are saved, and muted videos always mix', () async {
    SharedPreferences.setMockInitialValues({});
    await VideoPrefs.load();
    expect(VideoPrefs.startPaused.value, isFalse);
    expect(VideoPrefs.mixAudio.value, isFalse);
    VideoPrefs.muted.value = false;
    expect(VideoPrefs.mixes, isFalse);
    VideoPrefs.muted.value = true;
    expect(VideoPrefs.mixes, isTrue);
    VideoPrefs.muted.value = false;
    VideoPrefs.mixAudio.value = true;
    VideoPrefs.startPaused.value = true;
    expect(VideoPrefs.mixes, isTrue);
    final sp = await SharedPreferences.getInstance();
    expect(sp.getBool('videoMixAudio'), isTrue);
    expect(sp.getBool('videoStartPaused'), isTrue);
  });

  test('a link check asks plainly (no byte range), so a deleted preview file reads as 404', () async {
    final old = Embeds.client;
    // preview.redd.it: a ranged request for a deleted file gets "206 partial" of its not-found picture.
    Embeds.client = MockClient((r) async => r.headers.containsKey('Range') ? http.Response('x', 206) : http.Response('gone', 404));
    addTearDown(() => Embeds.client = old);
    expect(await probeStatus('https://preview.redd.it/abc.gif?format=mp4'), 404);
  });
}
