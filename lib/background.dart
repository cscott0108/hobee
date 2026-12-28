import 'dart:convert';
import 'dart:ui';
import 'package:flutter/material.dart' show DateUtils;
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:workmanager/workmanager.dart';
import 'app_active.dart';
import 'archive.dart' show ArchiveConfig, ArchiveProvider;
import 'following.dart';
import 'pace_log.dart';
import 'page_check.dart';
import 'public_sources.dart' show RedlibConfig;
import 'follows.dart';
import 'net_guard.dart';
import 'space.dart';
import 'start_lock.dart';

/// Settings → Background refresh: keeps the active Following profile up to date while the app is closed,
/// using Android's WorkManager. Android picks the exact time (at least the chosen interval apart, later in
/// Doze), so this keeps lists fresh but isn't live. Off by default.
class BackgroundRefresh {
  static const task = 'hobees.following.refresh';
  /// Each profile has its own task, which opens only that profile's data (your profile keeps the old name).
  static String taskFor(int profile) => profile == 0 ? task : '$task.p$profile';

  // Test seams.
  @visibleForTesting
  static Future<void> Function(String name, Map<String, dynamic> input, Duration every, Constraints c) register =
      (name, input, every, c) => Workmanager().registerPeriodicTask(name, task,
          frequency: every, constraints: c, inputData: input, existingWorkPolicy: ExistingPeriodicWorkPolicy.update);
  @visibleForTesting
  static Future<void> Function(String name) cancel = (name) => Workmanager().cancelByUniqueName(name);
  static final enabled = ValueNotifier<bool>(false);
  static final wifiOnly = ValueNotifier<bool>(true);
  static final chargingOnly = ValueNotifier<bool>(false);
  static final everyMinutes = ValueNotifier<int>(60);
  static const choices = [30, 60, 120, 240];
  /// The Following list background refresh keeps up to date; null: the one shown in Following.
  static final listId = ValueNotifier<int?>(null);

  /// Longest a background run keeps fetching (WorkManager stops workers after about 10 minutes).
  static const maxRun = Duration(minutes: 8);

  /// The saved settings only (the background task reads them too: they size each entry's rest).
  static void readPrefs(SharedPreferences sp) {
    enabled.value = sp.getBool('bgRefresh') ?? false;
    wifiOnly.value = sp.getBool('bgWifiOnly') ?? true;
    chargingOnly.value = sp.getBool('bgCharging') ?? false;
    final m = sp.getInt('bgEvery') ?? 60;
    everyMinutes.value = choices.contains(m) ? m : 60;
    listId.value = sp.getInt('bgList');
  }

  /// The list a background run refreshes: the chosen one while it still exists, else the one shown in Following.
  static Future<int?> listToRefresh() async {
    final chosen = listId.value;
    if (chosen != null && (await FollowStore.profiles()).any((p) => p.id == chosen)) return chosen;
    return FollowStore.active.value;
  }

  /// The last background run, for Settings: when, how long, entries checked, new posts, or why it didn't run.
  static const lastRunKey = 'bgLastRun';
  static Future<void> _noteRun(DateTime at, {int minutes = 0, int checked = 0, int posts = 0, String? skipped}) async {
    final sp = await SharedPreferences.getInstance();
    await sp.setString(lastRunKey, jsonEncode({'at': at.millisecondsSinceEpoch, 'min': minutes, 'checked': checked, 'posts': posts, 'skip': ?skipped}));
  }

  /// "Last run: 10:41 · 8 min · 84 checked · 12 new posts", or null before the first run.
  static String? lastRunText(SharedPreferences sp, {DateTime Function() now = DateTime.now}) {
    try {
      final m = jsonDecode(sp.getString(lastRunKey) ?? '') as Map<String, dynamic>;
      final at = DateTime.fromMillisecondsSinceEpoch(m['at'] as int);
      final today = DateUtils.isSameDay(at, now());
      final when = '${today ? '' : '${at.month}/${at.day} '}${at.hour.toString().padLeft(2, '0')}:${at.minute.toString().padLeft(2, '0')}';
      final skip = m['skip'] as String?;
      if (skip != null) return 'Last run: $when · skipped ($skip)';
      return 'Last run: $when · ${m['min']} min · ${m['checked']} checked · ${m['posts']} new posts';
    } catch (_) {
      return null;
    }
  }

  static Future<void> load() async {
    final sp = await SharedPreferences.getInstance();
    readPrefs(sp);
    for (final (n, k) in [(enabled, 'bgRefresh'), (wifiOnly, 'bgWifiOnly'), (chargingOnly, 'bgCharging')]) {
      n.addListener(() => sp.setBool(k, n.value).then((_) => schedule()));
    }
    everyMinutes.addListener(() => sp.setInt('bgEvery', everyMinutes.value).then((_) => schedule()));
    listId.addListener(() => listId.value == null ? sp.remove('bgList') : sp.setInt('bgList', listId.value!));
    await Workmanager().initialize(backgroundDispatcher);
    await schedule();
  }

  /// Registers (or replaces) the periodic task with the current settings, or cancels it when off.
  static Future<void> schedule() async {
    final name = taskFor(Space.id);
    try {
      if (!enabled.value) {
        await cancel(name);
        return;
      }
      await register(name, {'space': Space.id}, Duration(minutes: everyMinutes.value), _constraints());
    } catch (e) {
      debugPrint('background refresh schedule failed: $e');
    }
  }

  static Constraints _constraints() => Constraints(
        networkType: wifiOnly.value ? NetworkType.unmetered : NetworkType.connected,
        requiresCharging: chargingOnly.value,
        requiresBatteryNotLow: true,
      );

  /// Hobees left the screen (Home, another app, a pop-up bubble): start a background run now rather than
  /// waiting up to an hour for the next periodic one. At most once per [kickEvery]; a run already queued stays.
  static const kickEvery = Duration(minutes: 15);
  static DateTime? _kicked;
  @visibleForTesting
  static Future<void> Function(String name, Map<String, dynamic> input, Constraints c) runOnce =
      (name, input, c) => Workmanager().registerOneOffTask(name, task,
          constraints: c, inputData: input, existingWorkPolicy: ExistingWorkPolicy.keep);

  static Future<void> kick({DateTime Function() now = DateTime.now}) async {
    if (!enabled.value) return;
    final t = now();
    if (_kicked != null && t.difference(_kicked!) < kickEvery) return;
    _kicked = t;
    try {
      await runOnce('${taskFor(Space.id)}.now', {'space': Space.id}, _constraints());
    } catch (e) {
      debugPrint('background refresh kick failed: $e');
    }
  }

  @visibleForTesting
  static void debugResetKick() => _kicked = null;

  /// Saved while a background run is fetching, so a second one (the periodic task and a kick at once) stands
  /// down instead of doubling the archive's load. A killed run's mark runs out after [maxRun] and a minute.
  static const runningKey = 'bgRunningAt';

  /// Stops profile [profile]'s background refresh (the panic profile being turned off).
  static Future<void> stop(int profile) => cancel(taskFor(profile));

  /// In the background task, before anything is read: opens the profile the task belongs to. False when it's
  /// the panic profile and that's off (its task is cancelled then).
  static Future<bool> openProfile(Map<String, dynamic>? input) async {
    final v = input?['space'];
    final id = v is int ? v : 0;
    if (id != 0 && !await StartLock.isOn()) {
      await cancel(taskFor(id));
      return false;
    }
    Space.open(id);
    return true;
  }

  /// Whether this run may go online. On a Wi-Fi it can't recognise (Android hides the name in the background, and
  /// a reconnect looks like another network) a run with your own Redlib still goes, through the SecuRDP link only.
  /// A run that doesn't go is noted, for Settings and the pace log.
  @visibleForTesting
  static Future<bool> mayGoOnline() async {
    final net = await NetGuard.backgroundRefused();
    if (net == null) return true;
    if (net.type == NetType.wifi && RedlibConfig.own && RedlibConfig.enabled.value) {
      NetGuard.tunnelOnly();
      // For this run only (not saved): the archive can't be reached, so the round leaves it to your Redlib.
      ArchiveConfig.enabled.value = {...ArchiveConfig.enabled.value}..remove(ArchiveProvider.arcticShift);
      await PaceLog.marker('bg_tunnel', 'wifi_not_recognised');
      return true;
    }
    final (why, tag) = switch (net.type) {
      NetType.cellular => ('mobile data not allowed', 'mobile_data_off'),
      NetType.none => ('no connection', 'no_connection'),
      NetType.vpn => ('VPN not trusted', 'vpn_not_trusted'),
      _ => ('Wi-Fi not trusted', 'wifi_not_recognised'),
    };
    await _noteRun(DateTime.now(), skipped: why);
    await PaceLog.marker('bg_skip', 'why=$tag');
    return false;
  }

  /// One background pass: continue (or start) the chosen list's refresh round for up to [maxRun].
  static Future<bool> run({DateTime Function() now = DateTime.now}) async {
    final sp = await SharedPreferences.getInstance();
    await sp.reload();
    final other = sp.getInt(runningKey);
    if (other != null && now().millisecondsSinceEpoch - other < (maxRun + const Duration(minutes: 1)).inMilliseconds) {
      await PaceLog.marker('bg_skip', 'why=other_run');
      return true; // another run is on it
    }
    final start = now();
    await sp.setInt(runningKey, start.millisecondsSinceEpoch);
    try {
      await FollowStore.load();
      final pid = await listToRefresh();
      if (pid == null) {
        await PaceLog.marker('bg_skip', 'why=no_list');
        return true;
      }
      final src = followingKey(pid);
      final end = start.add(maxRun);
      var first = true, posts = 0;
      final checks = Following.checksDone, pages = Following.mirrorPagesRead;
      while (now().isBefore(end)) {
        // Hobees is open: its own update carries on, so this run stops (checked between batches).
        if (await AppActive.openElsewhere(now: now)) break;
        final n = await Following.fetchMore(src, fromStart: first);
        first = false;
        if (n > 0) posts += n;
        if (n < 0 || !Following.refreshing(src)) break;
      }
      // The archive is behind: the mirror pass the foreground refresher would run (top pages' newest posts from
      // a Redlib mirror), in whatever time this run has left. Not while Hobees is open: its own refresher does it.
      if (now().isBefore(end) && !await AppActive.openElsewhere(now: now) && Following.takeMirrorTurn(src)) {
        await Following.mirrorTop(src, until: end, keepGoing: () async => !await AppActive.openElsewhere(now: now));
      }
      await _noteRun(start, minutes: now().difference(start).inMinutes, checked: Following.checksDone - checks, posts: posts);
      // Something was read: that's the list's last success too (shown at the end of the Following page's bar).
      if (Following.checksDone - checks + Following.mirrorPagesRead - pages > 0) await PageCheck.success(src);
    } finally {
      await sp.remove(runningKey);
    }
    return true;
  }
}

/// WorkManager entry point (runs in a background isolate, without the UI).
@pragma('vm:entry-point')
void backgroundDispatcher() {
  Workmanager().executeTask((task, input) async {
    DartPluginRegistrant.ensureInitialized();
    PaceLog.inBackgroundTask = true; // its requests show as 'background' in the archive pace log
    try {
      if (!await BackgroundRefresh.openProfile(input)) return true;
      final sp = await SharedPreferences.getInstance();
      BackgroundRefresh.readPrefs(sp); // the chosen interval sizes each entry's rest
      await Following.loadPrefs(); // "Faster Following updates" applies here too
      await RedlibConfig.load(); // the mirror pass uses your chosen Redlib instance and on/off setting
      await ArchiveConfig.load(); // Arctic Shift switched off: the round skips it and your Redlib takes over
      // Wi-Fi safety: only on the connection last seen trusted (or mobile data if allowed). Never reads the
      // Wi-Fi name in the background, so no 'location all the time' permission. On any other Wi-Fi: only through
      // the SecuRDP link, if you have one.
      if (!await BackgroundRefresh.mayGoOnline()) return true;
      return await BackgroundRefresh.run();
    } catch (e) {
      debugPrint('background refresh failed: $e');
      return true; // don't let WorkManager retry in a tight loop; the next period tries again
    }
  });
}
