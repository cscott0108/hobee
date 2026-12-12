import 'package:flutter_test/flutter_test.dart';
import 'package:hobee/app_active.dart';

void main() {
  tearDown(() => AppActive.set(true));

  test('wait returns at once while on screen', () async {
    AppActive.set(true);
    var done = false;
    AppActive.wait().then((_) => done = true);
    await Future<void>.delayed(Duration.zero);
    expect(done, isTrue);
  });

  test('wait holds work in the background until Hobees comes back', () async {
    AppActive.set(false);
    var done = false;
    AppActive.wait().then((_) => done = true);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(done, isFalse);
    AppActive.set(true);
    await Future<void>.delayed(Duration.zero);
    expect(done, isTrue);
  });
}
