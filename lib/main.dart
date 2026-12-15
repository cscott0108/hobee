import 'background.dart';
import 'following_ui.dart';
import 'follows.dart';
import 'dart:async';
import 'package:flutter/material.dart';
import 'saved_ui.dart';
import 'crash_log.dart';
import 'glass.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'accounts.dart';
import 'player.dart';
import 'screen_awake.dart';
import 'app_active.dart';
import 'app_lock.dart';
import 'app_lock_ui.dart';
import 'panic_profile.dart';
import 'space.dart';
import 'start_lock.dart';
import 'db.dart';
import 'following.dart';
import 'hide_gestures.dart';
import 'pace_log.dart';
import 'perf_log.dart';
import 'archive.dart';
import 'dedupe.dart' show Dedupe;
import 'public_sources.dart';
import 'auth.dart';
import 'filters.dart';
import 'deep_search.dart';
import 'nav.dart';
import 'nav_bar.dart';
import 'posts_view.dart';
import 'search.dart';
import 'source_bar.dart';
import 'settings.dart';
import 'sub_search.dart';
import 'sub_users.dart';
import 'viewed.dart';
import 'updater.dart';
import 'net_guard.dart';
import 'net_ui.dart';
import 'reddit_session.dart';
import 'reddit_login.dart';
import 'downloaded.dart';
import 'removed_media.dart';
import 'shared_link.dart';

const accent = Color(0xFFE53935);
final themeMode = ValueNotifier<ThemeMode>(ThemeMode.system);

void main() {
  runZonedGuarded(_main, (e, s) => CrashLog.record(e, s));
}

Future<void> _main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // Panic profile on: the PIN picks whose data opens, before any of it is read.
  var startLock = false;
  try {
    startLock = await StartLock.isOn();
  } catch (_) {} // unreadable: start as before (the app lock still asks if it's on)
  if (startLock) {
    // A switch from the lock screen restarts into the profile whose PIN was just typed, without asking again.
    int? switched;
    try {
      switched = await StartLock.takeSwitch();
    } catch (_) {}
    Space.open(switched ?? await StartLock.ask(_theme(Brightness.light), _theme(Brightness.dark)));
    AppLock.unlockedAtStart = true;
  }
  await _safe('crashlog', CrashLog.init);
  final sp = await SharedPreferences.getInstance();
  // If the last launch died before the first frame settled, start in safe mode: drop saved search state.
  if (sp.getBool('booting') ?? false) {
    CrashLog.record('Previous launch did not finish; search state reset (safe mode)', null, 'boot');
    await _safe('reset', () async {
      for (final k in sp.getKeys().toList()) {
        if (k.startsWith('filters.') || k == 'mediaFilter') await sp.remove(k);
      }
    });
  }
  await sp.setBool('booting', true);
  themeMode.value = ThemeMode.values[(sp.getInt('theme') ?? 0).clamp(0, ThemeMode.values.length - 1)];
  // Wi-Fi safety first: it installs the request gate before anything goes online.
  await _safe('net', NetGuard.load);
  await _safe('filters', loadFilterPrefs);
  await _safe('archive', ArchiveConfig.load);
  await _safe('redlib', RedlibConfig.load);
  await _safe('recents', Recents.load);
  await _safe('deepHistory', () async => DeepHistory.load());
  await _safe('subHistory', SubHistory.load);
  await _safe('subNav', () async => initSubNav());
  await _safe('viewed', Viewed.load);
  await _safe('follows', FollowStore.load);
  await _safe('downloads', Downloaded.load);
  await _safe('removedMedia', RemovedMedia.load);
  await _safe('background', BackgroundRefresh.load);
  await _safe('followPace', Following.loadPrefs);
  await _safe('updater', Updater.load);
  PaceLog.marker('app_start').ignore();
  // Older builds saved suggestion filter choices; they are gone now, so drop the key.
  await _safe('suggest', () async => sp.remove('suggestPrefs'));
  await _safe('video', VideoPrefs.load);
  await _safe('awake', ScreenAwake.load);
  AppLock.viewingProfile = () => mainTab.value == 1 ? followingProfile(deepSource.value ?? '') : null;
  ScreenAwake.onIdle = AppLock.idle;
  AppLock.otherProfileFor = StartLock.otherProfileFor;
  AppLock.switchTo = StartLock.switchTo;
  await _safe('lock', AppLock.load);
  await _safe('panic', PanicProfile.load);
  await _safe('hide', HideGestures.load);
  await _safe('auth', Auth.i.init);
  await _safe('session', RedditSession.load);
  // Thumbs are decoded at display size (cacheWidth). 256 MB used to leave room for the viewer's prefetched
  // originals; loading ahead is off by default now, and a full 256 MB cache was most of Hobees' memory in use.
  PaintingBinding.instance.imageCache
    ..maximumSizeBytes = 128 << 20
    ..maximumSize = 600;
  runApp(const HobeeApp());
  // Startup counts as finished once the first frames are on screen. The old fixed 6 s timer also fired safe
  // mode when the app was simply closed or swiped away during those first seconds.
  WidgetsBinding.instance.addPostFrameCallback((_) => Timer(const Duration(seconds: 2), () => sp.setBool('booting', false)));
  AppLifecycleListener(onPause: () => sp.setBool('booting', false), onDetach: () => sp.setBool('booting', false));
  AppLifecycleListener(onPause: AppLock.paused, onResume: AppLock.resumed);
  AppActive.watch(sp);
  // Off screen (Home, another app, a pop-up bubble): the background refresh picks up the Following round now.
  AppLifecycleListener(onHide: () => _safe('bgKick', BackgroundRefresh.kick));
  currentSource.addListener(Dedupe.dropQueued); // a page's duplicate checks don't follow you to the next one
  // A link shared to Hobees: read after the app lock had its say on start or resume, so it waits behind it.
  WidgetsBinding.instance.addPostFrameCallback((_) => SharedLinks.check());
  AppLifecycleListener(onResume: SharedLinks.check);
  // Older saved posts get their user/subreddit lookup columns once the app is up (a few seconds of work, in
  // small chunks, the first time after the update).
  Timer(const Duration(seconds: 5), () => _safe('channels', () => Db.backfillChannels()));
  // A newer Hobees release on GitHub (Settings → Updates → Check when Hobees opens).
  Timer(const Duration(seconds: 8), () => _safe('update', Updater.checkQuietly));
  Archive.window = () {
    final r = dateRange.value;
    return r == null ? null : (start: r.start.millisecondsSinceEpoch ~/ 1000, end: r.end.add(const Duration(days: 1)).millisecondsSinceEpoch ~/ 1000);
  };
  AppLifecycleListener(onResume: () => _safe('update', Updater.checkQuietly)); // at most every 6 h
  // CPU, memory and smoothness samples in the pace log while Hobees is on screen.
  PerfLog.work = () {
    final (c, cw) = MediaCheck.work;
    final (h, hw, f, fw) = Dedupe.work;
    return 'checks=$c/$cw;hashes=$h/$hw;frames=$f/$fw';
  };
  PerfLog.start();
  searchQuery.addListener(() => PerfLog.soon('search'));
}

/// One failing restore must never stop the app from opening.
Future<void> _safe(String what, Future<void> Function() f) async {
  try {
    await f();
  } catch (e, s) {
    CrashLog.record('startup $what: $e', s, 'boot');
  }
}

ThemeData _theme(Brightness b) => ThemeData(
      useMaterial3: true,
      scaffoldBackgroundColor: Colors.transparent,
      canvasColor: b == Brightness.dark ? const Color(0xFF161214) : const Color(0xFFFFF6F5),
      colorScheme: ColorScheme.fromSeed(seedColor: accent, primary: accent, brightness: b),
      appBarTheme: const AppBarTheme(centerTitle: false, backgroundColor: Colors.transparent, surfaceTintColor: Colors.transparent, scrolledUnderElevation: 0, elevation: 0),
      dialogTheme: DialogThemeData(
        backgroundColor: (b == Brightness.dark ? const Color(0xFF1A1A1A) : Colors.white).withValues(alpha: 0.88),
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(28), side: BorderSide(color: Colors.white.withValues(alpha: b == Brightness.dark ? 0.14 : 0.8))),
      ),
      chipTheme: ChipThemeData(
        backgroundColor: (b == Brightness.dark ? Colors.white : Colors.white).withValues(alpha: b == Brightness.dark ? 0.08 : 0.55),
        selectedColor: accent.withValues(alpha: 0.18),
        side: BorderSide(color: (b == Brightness.dark ? Colors.white : Colors.black).withValues(alpha: 0.12)),
        shape: const StadiumBorder(),
      ),
      segmentedButtonTheme: SegmentedButtonThemeData(style: ButtonStyle(
        backgroundColor: WidgetStateProperty.resolveWith((s) => s.contains(WidgetState.selected) ? accent.withValues(alpha: 0.18) : Colors.white.withValues(alpha: b == Brightness.dark ? 0.06 : 0.5)),
      )),
    );

class HobeeApp extends StatelessWidget {
  const HobeeApp({super.key});
  @override
  Widget build(BuildContext context) => ValueListenableBuilder(
        valueListenable: themeMode,
        builder: (_, m, _) => MaterialApp(
          title: 'Hobees',
          scaffoldMessengerKey: messengerKey,
          navigatorKey: navKey,
          debugShowCheckedModeBanner: false,
          theme: _theme(Brightness.light),
          darkTheme: _theme(Brightness.dark),
          themeMode: m,
          home: const Home(),
          // Every touch restarts the keep-screen-on idle limit.
          // The app lock covers everything, dialogs and pages included.
          builder: (_, child) => LockGate(
            child: Listener(
              behavior: HitTestBehavior.translucent,
              onPointerDown: (_) => ScreenAwake.touched(),
              // Wi-Fi safety's banner sits above every page while Hobees is paused.
              child: NetBanner(child: child ?? const SizedBox()),
            ),
          ),
        ),
      );
}

class Home extends StatefulWidget {
  const Home({super.key});
  @override
  State<Home> createState() => _HomeState();
}

class _HomeState extends State<Home> {
  int tab = 0;
  String homeSrc = currentSource.value;

  @override
  void initState() {
    super.initState();
    Auth.i.addListener(_r);
    mainTab.addListener(_tab);
    deepSource.addListener(_syncDeep);
  }

  void _r() => mounted ? setState(() {}) : null;

  void _tab() {
    final t = mainTab.value;
    if (t == tab) return;
    if (tab == 0) homeSrc = currentSource.value;
    setState(() => tab = t);
    // Apply the new tab's source after the old tab has gone inactive.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (tab == 0) currentSource.value = homeSrc;
      if (tab == 1 && deepSource.value != null) currentSource.value = deepSource.value!;
    });
  }

  void _syncDeep() {
    if (tab == 1 && deepSource.value != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => currentSource.value = deepSource.value!);
    }
  }

  @override
  void dispose() {
    Auth.i.removeListener(_r);
    mainTab.removeListener(_tab);
    deepSource.removeListener(_syncDeep);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: pageBackground(context),
      child: Scaffold(
        extendBody: true,
        backgroundColor: Colors.transparent,
        body: IndexedStack(index: tab, children: [
          // Home: the client-ID login, or your own Reddit session (Phase 7); otherwise the no-login start page.
          ValueListenableBuilder(
            valueListenable: RedditSession.cookie,
            builder: (_, c, _) => Auth.i.loggedIn || c != null ? const PostsView() : const LoginPrompt(),
          ),
          const DeepSearchScreen(),
          const SearchScreen(),
          const SettingsScreen(),
        ]),
        bottomNavigationBar: HobeeNavBar(selected: tab, accent: accent, onSelect: (i) => mainTab.value = i, note: tab == 0 ? versionLabel : null),
      ),
    );
  }
}

class LoginPrompt extends StatelessWidget {
  const LoginPrompt({super.key});
  @override
  Widget build(BuildContext context) => SafeArea(
        child: Center(
          child: Padding(
            padding: const EdgeInsets.all(32),
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              Image.asset('assets/icon/logo.png', width: 88, height: 88),
              const SizedBox(height: 12),
              Text('Hobees', style: Theme.of(context).textTheme.headlineMedium?.copyWith(fontWeight: FontWeight.bold)),
              const SizedBox(height: 8),
              const Text('Your Reddit media, ad-free.', textAlign: TextAlign.center),
              const SizedBox(height: 24),
              FilledButton.icon(onPressed: () => startLogin(context), icon: const Icon(Icons.login), label: const Text('Log in with Reddit')),
              TextButton(
                key: const Key('home-session-login'),
                onPressed: () => startSessionLogin(context),
                child: const Text('Or log in on reddit.com (no client ID)'),
              ),
              const SizedBox(height: 12),
              OutlinedButton.icon(
                key: const Key('home-following'),
                onPressed: () => openFollowing(),
                icon: const Icon(Icons.dynamic_feed),
                label: const Text('Following (no login)'),
              ),
              const SizedBox(height: 12),
              OutlinedButton.icon(
                key: const Key('home-gallery'),
                onPressed: () => openSavedGallery(context),
                icon: const Icon(Icons.photo_library_outlined),
                label: const Text('Hobees gallery'),
              ),
              if (Auth.i.lastError != null) ...[
                const SizedBox(height: 16),
                Text(Auth.i.lastError!, style: const TextStyle(color: accent), textAlign: TextAlign.center),
              ],
            ]),
          ),
        ),
      );
}
