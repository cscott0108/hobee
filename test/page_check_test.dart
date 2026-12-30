import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:hobee/db.dart';
import 'package:hobee/following.dart';
import 'package:hobee/follows.dart';
import 'package:hobee/load_status_bar.dart';
import 'package:hobee/page_check.dart';
import 'package:hobee/public_sources.dart' show RedlibConfig;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  const src = 'sr:sample_sub_check';
  final t0 = DateTime.utc(2026, 12, 23, 12);

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    final d = await Db.db;
    await d.delete('cursors');
    await d.delete('follows');
    await d.delete('profiles');
  });

  test('last success stays when a check fails; the failure shows until the success after next', () async {
    await PageCheck.success(src, now: t0);
    var r = await PageCheck.read(src);
    expect(checkText(r, now: t0.add(const Duration(minutes: 10))), 'last success 10m ago');
    expect(r.failedLast, isFalse);

    await PageCheck.failure(src, Exception('HTTP 530'), now: t0.add(const Duration(minutes: 10)));
    r = await PageCheck.read(src);
    expect(r.failedLast, isTrue);
    expect(r.why, 'HTTP 530');
    expect(checkText(r, now: t0.add(const Duration(minutes: 10, seconds: 10))), 'last success 10m ago · failed just now');

    // The next check works: the failure before it still shows once.
    await PageCheck.success(src, now: t0.add(const Duration(minutes: 20)));
    r = await PageCheck.read(src);
    expect(r.failedLast, isFalse);
    expect(checkText(r, now: t0.add(const Duration(minutes: 20))), 'last success just now · failed 10m ago');

    // And the one after that: two successes in a row, the old failure is gone.
    await PageCheck.success(src, now: t0.add(const Duration(minutes: 30)));
    expect(checkText(await PageCheck.read(src), now: t0.add(const Duration(minutes: 30))), 'last success just now');
  });

  test('a page that never worked says so', () async {
    await PageCheck.failure(src, 'timed out', now: t0);
    expect(checkText(await PageCheck.read(src), now: t0.add(const Duration(hours: 1))), 'no success yet · failed 1h ago');
  });

  test('the bar ends with the last success, and says when the last check failed', () {
    final now = t0.add(const Duration(minutes: 5));
    final ok = CheckRecord(ok: t0.subtract(const Duration(hours: 1)).millisecondsSinceEpoch);
    expect(loadStatusLine(following: false, busy: false, newer: 0, older: 0, check: ok, now: now), 'Done · +0 newer · +0 older · last success 1h ago');
    final failed = CheckRecord(ok: ok.ok, fail: now.millisecondsSinceEpoch, why: 'HTTP 530');
    expect(loadStatusLine(following: false, busy: false, newer: 0, older: 0, check: failed, now: now),
        'Check failed · +0 newer · +0 older · last success 1h ago · failed just now');
    expect(loadStatusLine(following: true, busy: false, followingLine: 'Update stopped (timed out) · pull down to retry', newer: 2, older: 0, check: failed, now: now),
        'Update stopped (timed out) · pull down to retry · +2 newer · +0 older · last success 1h ago · failed just now');
    expect(loadStatusLine(following: false, busy: true, newer: 0, older: 0, check: failed, now: now), 'Loading posts… · +0 newer · +0 older');

    // Your Redlib's link is down: both bars say so, also after a later Following round that didn't ask Redlib.
    const down = 'Secure path not connected · open SecuRDP · +0 newer · +0 older · last success 1h ago · failed just now';
    for (final why in ['Redlib: secure path not connected', 'Arctic Shift is off · Secure path not connected · open SecuRDP']) {
      final r = CheckRecord(ok: ok.ok, fail: now.millisecondsSinceEpoch, why: why);
      expect(loadStatusLine(following: false, busy: false, newer: 0, older: 0, check: r, now: now), down);
      expect(loadStatusLine(following: true, busy: false, followingLine: 'Arctic Shift is off (Settings) · newest posts through your Redlib', newer: 0, older: 0, check: r, now: now), down);
    }
  });

  test('a followed page counts as checked for 15 minutes after a Redlib pass read it', () async {
    final pid = await FollowStore.createProfile('Check');
    await FollowStore.add(pid, const [Follow(FollowKind.sub, 'sample_sub_check')]);
    await FollowStore.setActive(pid);
    RedlibConfig.enabled.value = true;
    expect(await Following.checkedRecently(src, now: t0), isNull, reason: 'never read');
    await Db.setCursor('mirror|${followingKey(pid)}|r/sample_sub_check',
        jsonEncode({'t': 1, 'b': 1, 'id': 't3_x', 'at': t0.millisecondsSinceEpoch}));
    expect(await Following.checkedRecently(src, now: t0.add(const Duration(minutes: 5))), t0.toLocal());
    expect(await Following.checkedRecently(src, now: t0.add(const Duration(minutes: 16))), isNull);
    expect(await Following.checkedRecently('sr:sample_sub_other', now: t0), isNull, reason: 'not followed');
    expect(await Following.checkedRecently('$src?q=cats', now: t0), isNull, reason: 'a search in it');

    // The page's own refresh asked Redlib too: that counts as well.
    final later = t0.add(const Duration(minutes: 20));
    await Following.pageChecked(src, now: later);
    expect(await Following.checkedRecently(src, now: later.add(const Duration(minutes: 5))), later.toLocal());

    // Redlib off: the archive round's check time counts instead.
    RedlibConfig.enabled.value = false;
    addTearDown(() => RedlibConfig.enabled.value = true);
    expect(await Following.checkedRecently(src, now: t0), isNull);
    await Db.setCursor('${followingKey(pid)}|r/sample_sub_check', jsonEncode({'at': t0.millisecondsSinceEpoch, 'done': false, 'n': 0}));
    expect(await Following.checkedRecently(src, now: t0.add(const Duration(minutes: 1))), t0.toLocal());
  });
}
