import 'dart:async';
import 'package:flutter/widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Whether Hobees is on screen. Work the app does by itself (the Following round, duplicate hashing) waits here
/// while it's in the background: Android killed it for using too much CPU after it was left. The scheduled
/// background refresh runs in its own engine, where this stays true, so it isn't held up.
class AppActive {
  static final on = ValueNotifier<bool>(true);

  /// Saved while Hobees is on screen (refreshed every [beat]), so the background refresh, which runs in its own
  /// engine, can tell and leave the archive to the open app: two updates at once only earn more "slow down".
  static const onScreenKey = 'appOnScreenAt';
  static const beat = Duration(minutes: 2);
  static Timer? _beat;

  /// Main app only: follow the app's lifecycle. A pulled-down shade (inactive) still counts as on screen.
  static void watch(SharedPreferences sp) {
    void mark() {
      _beat?.cancel();
      _beat = null;
      if (on.value) {
        void now() => sp.setInt(onScreenKey, DateTime.now().millisecondsSinceEpoch);
        now();
        _beat = Timer.periodic(beat, (_) => now());
      } else {
        sp.remove(onScreenKey);
      }
    }
    mark();
    AppLifecycleListener(onStateChange: (s) {
      set(s == AppLifecycleState.resumed || s == AppLifecycleState.inactive);
      mark();
    });
  }

  /// Background task: true when the open app was on screen within the last two beats (a killed app's stale mark
  /// runs out by itself).
  static Future<bool> openElsewhere({DateTime Function() now = DateTime.now}) async {
    final sp = await SharedPreferences.getInstance();
    await sp.reload();
    final t = sp.getInt(onScreenKey);
    return t != null && now().millisecondsSinceEpoch - t < (beat * 2).inMilliseconds;
  }

  @visibleForTesting
  static void set(bool v) => on.value = v;

  /// Returns at once while on screen; otherwise when Hobees comes back.
  static Future<void> wait() {
    if (on.value) return Future.value();
    final c = Completer<void>();
    void l() {
      if (on.value && !c.isCompleted) {
        on.removeListener(l);
        c.complete();
      }
    }
    on.addListener(l);
    return c.future;
  }
}

/// A user or subreddit page loading: the Following round waits until it's done (and a few seconds more, as a
/// page often asks for its next batch right away), so the page gets the archive's whole allowance.
class PageLoad {
  static int _n = 0;
  static DateTime? _ended;
  static const settle = Duration(seconds: 5);
  @visibleForTesting
  static Duration poll = const Duration(milliseconds: 500);

  static Future<T> run<T>(Future<T> Function() f) async {
    _n++;
    try {
      return await f();
    } finally {
      _n--;
      _ended = DateTime.now();
    }
  }

  static bool get busy {
    final e = _ended;
    return _n > 0 || (e != null && DateTime.now().difference(e) < settle);
  }

  static Future<void> wait() async {
    while (busy) {
      await Future<void>.delayed(poll);
    }
  }

  @visibleForTesting
  static void reset() {
    _n = 0;
    _ended = null;
  }
}
