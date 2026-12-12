import 'dart:async';
import 'package:flutter/widgets.dart';

/// Whether Hobees is on screen. Work the app does by itself (the Following round, duplicate hashing) waits here
/// while it's in the background: Android killed it for using too much CPU after it was left. The scheduled
/// background refresh runs in its own engine, where this stays true, so it isn't held up.
class AppActive {
  static final on = ValueNotifier<bool>(true);

  /// Main app only: follow the app's lifecycle. A pulled-down shade (inactive) still counts as on screen.
  static void watch() {
    AppLifecycleListener(onStateChange: (s) => set(s == AppLifecycleState.resumed || s == AppLifecycleState.inactive));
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
