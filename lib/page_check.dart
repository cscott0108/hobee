import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'age.dart';
import 'db.dart';

/// When a page (Following, a subreddit or a user) last read its newest posts without a problem, and when a check
/// failed since the success before that one (0: none). Kept in the cursors table, so it survives a restart.
class CheckRecord {
  final int ok, fail; // ms since epoch, 0 = never
  final String? why;
  const CheckRecord({this.ok = 0, this.fail = 0, this.why});

  /// The latest check failed.
  bool get failedLast => fail > ok;
}

class PageCheck {
  static String _key(String source) => 'check|$source';

  /// Bumped on every record, so an open status bar reads it again.
  static final version = ValueNotifier<int>(0);

  static Future<CheckRecord> read(String source) async {
    final v = (await Db.cursor(_key(source))).$1;
    if (v == null) return const CheckRecord();
    try {
      final m = jsonDecode(v) as Map;
      return CheckRecord(ok: m['ok'] as int? ?? 0, fail: m['fail'] as int? ?? 0, why: m['why'] as String?);
    } catch (_) {
      return const CheckRecord();
    }
  }

  static Future<void> _write(String source, CheckRecord r) async {
    await Db.setCursor(_key(source), jsonEncode({'ok': r.ok, if (r.fail > 0) 'fail': r.fail, 'why': ?r.why}));
    version.value++;
  }

  /// A check got the newest posts. A failure since the success before stays shown once (the check before this
  /// one failed); an older one is dropped.
  static Future<void> success(String source, {DateTime? now}) async {
    final old = await read(source);
    final keep = old.fail > old.ok;
    await _write(source, CheckRecord(ok: (now ?? DateTime.now()).millisecondsSinceEpoch, fail: keep ? old.fail : 0, why: keep ? old.why : null));
  }

  /// A check failed: the last success stays as it was.
  static Future<void> failure(String source, Object why, {DateTime? now}) async {
    final old = await read(source);
    final w = '$why'.replaceFirst('Exception: ', '');
    await _write(source, CheckRecord(ok: old.ok, fail: (now ?? DateTime.now()).millisecondsSinceEpoch, why: w.length > 120 ? '${w.substring(0, 120)}…' : w));
  }
}

/// "just now", "10m ago", "2h ago".
String agoText(int ms, {DateTime? now}) {
  final a = shortAge(ms ~/ 1000, now: now);
  return a == 'now' ? 'just now' : '$a ago';
}

/// The end of the status bar's line: "last success 10m ago" and, when a check failed since the success before,
/// "failed just now".
String checkText(CheckRecord r, {DateTime? now}) => [
      if (r.ok > 0) 'last success ${agoText(r.ok, now: now)}' else if (r.fail > 0) 'no success yet',
      if (r.fail > 0) 'failed ${agoText(r.fail, now: now)}',
    ].join(' · ');
