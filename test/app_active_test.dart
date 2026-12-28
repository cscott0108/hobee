import 'package:flutter_test/flutter_test.dart';
import 'package:hobee/app_active.dart';
import 'package:shared_preferences/shared_preferences.dart';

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

  test('page reloads in the background become one on return', () async {
    final w = WhenOnScreen();
    var again = 0;
    expect(w.run(() => again++), isTrue);
    AppActive.set(false);
    for (var i = 0; i < 5; i++) {
      expect(w.run(() => again++), isFalse);
    }
    expect(again, 0);
    AppActive.set(true);
    await Future<void>.delayed(Duration.zero);
    expect(again, 1);
    expect(w.run(() => again++), isTrue);
  });

  test('the background refresh sees an open app for two beats, then not', () async {
    final t0 = DateTime(2026, 12, 11, 17);
    SharedPreferences.setMockInitialValues({AppActive.onScreenKey: t0.millisecondsSinceEpoch});
    expect(await AppActive.openElsewhere(now: () => t0.add(const Duration(minutes: 3))), isTrue);
    expect(await AppActive.openElsewhere(now: () => t0.add(const Duration(minutes: 5))), isFalse,
        reason: 'a killed app no longer holds the background refresh back');
    SharedPreferences.setMockInitialValues({});
    expect(await AppActive.openElsewhere(now: () => t0), isFalse);
  });
}
