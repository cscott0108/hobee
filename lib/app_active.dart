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

/// Runs a page's refresh for new saved posts only while Hobees is on screen: any number of [run]s in the background
/// become one when it's back.
class WhenOnScreen {
  bool _waiting = false;

  /// True: on screen, carry on now. False: [again] is called once Hobees is back.
  bool run(void Function() again) {
    if (AppActive.on.value) return true;
    if (!_waiting) {
      _waiting = true;
      AppActive.wait().then((_) {
        _waiting = false;
        again();
      });
    }
    return false;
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

  /// Pages loading right now, by source, with how many loads each has running (for the ring in the top bar).
  static final loading = ValueNotifier<Map<String, int>>(const {});

  static void _count(String? source, int by) {
    if (source == null) return;
    final m = Map<String, int>.of(loading.value);
    final n = (m[source] ?? 0) + by;
    if (n > 0) {
      m[source] = n;
    } else {
      m.remove(source);
    }
    loading.value = m;
  }

  static Future<T> run<T>(Future<T> Function() f, {String? source}) async {
    _n++;
    _count(source, 1);
    try {
      return await f();
    } finally {
      _n--;
      _count(source, -1);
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
    loading.value = const {};
  }
}
