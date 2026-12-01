import 'package:flutter_test/flutter_test.dart';
import 'package:hobee/download.dart';

void main() {
  test('a download shows as active until it ends, even when it fails; a queue shows every item first', () async {
    Downloader.queue(['a', 'b']);
    expect(Downloader.active.value, {'a', 'b'});
    await Downloader.tracking('a', () async {
      expect(Downloader.active.value, contains('a'));
    });
    expect(Downloader.active.value, {'b'});
    await expectLater(Downloader.tracking('b', () async => throw StateError('x')), throwsStateError);
    expect(Downloader.active.value, isEmpty);
  });

  test('download all marks its post until it ends, even when it fails', () async {
    await Downloader.bulkFor('p1', () async {
      expect(Downloader.bulk.value, {'p1'});
    });
    expect(Downloader.bulk.value, isEmpty);
    await expectLater(Downloader.bulkFor('p2', () async => throw StateError('x')), throwsStateError);
    expect(Downloader.bulk.value, isEmpty);
  });
}
