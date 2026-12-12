import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'app_active.dart';
import 'app_lock.dart' show AppLock;
import 'archive.dart' show appVersion;
import 'net_guard.dart' show NetGuard;
import 'nav.dart';

/// This build's number, set by CI (`--dart-define=BUILD_NUMBER`). 0 for builds from before the updater.
const buildNumber = int.fromEnvironment('BUILD_NUMBER');

/// The version shown on Home: "1.6.7-4404" (just "1.6.7" for builds without a number).
String get versionLabel => buildNumber == 0 ? appVersion : '$appVersion-$buildNumber';

/// Where releases are published (CI, on every merge into main).
const releasesRepo = 'cscott0108/hobee';

/// One published release.
class Release {
  final int build;
  final String title, notes, apkUrl;
  final int size;
  const Release(this.build, this.title, this.notes, this.apkUrl, this.size);

  bool get newer => build > buildNumber;

  /// From GitHub's "latest release" answer; null when it isn't a Hobees build with an APK.
  static Release? fromJson(Map j) {
    final m = RegExp(r'^build-(\d+)$').firstMatch('${j['tag_name'] ?? ''}');
    if (m == null) return null;
    for (final a in (j['assets'] is List ? j['assets'] as List : const [])) {
      final name = '${a['name'] ?? ''}';
      final url = '${a['browser_download_url'] ?? ''}';
      if (name.endsWith('.apk') && url.startsWith('https://github.com/$releasesRepo/')) {
        return Release(int.parse(m.group(1)!), '${j['name'] ?? name}', '${j['body'] ?? ''}'.trim(), url, (a['size'] as num?)?.toInt() ?? 0);
      }
    }
    return null;
  }
}

/// Settings → Updates: finds a newer Hobees release on GitHub, downloads it inside the app and hands it to
/// Android's installer (which asks you first). Asks GitHub one question, the latest release; sends nothing else.
class Updater {
  static const _ch = MethodChannel('hobee/update');
  static final checkOnOpen = ValueNotifier<bool>(true);
  /// Download progress 0..1 while downloading, else null.
  static final progress = ValueNotifier<double?>(null);

  static Future<void> load() async {
    final sp = await SharedPreferences.getInstance();
    checkOnOpen.value = sp.getBool('updateCheck') ?? true;
    checkOnOpen.addListener(() => sp.setBool('updateCheck', checkOnOpen.value));
    unawaited(_cleanup());
  }

  @visibleForTesting
  static http.Client Function() client = http.Client.new;

  /// The latest published release, or null when there is none. Throws when GitHub can't be reached.
  static Future<Release?> latest() async {
    final c = client();
    try {
      final r = await c.get(Uri.https('api.github.com', '/repos/$releasesRepo/releases/latest'),
          headers: {'Accept': 'application/vnd.github+json', 'User-Agent': 'hobees-update'}).timeout(const Duration(seconds: 15));
      if (r.statusCode == 404) return null;
      if (r.statusCode != 200) throw HttpException('GitHub answered ${r.statusCode}');
      return Release.fromJson(jsonDecode(r.body) as Map);
    } finally {
      c.close();
    }
  }

  static Future<File> _file() async => File('${(await getTemporaryDirectory()).path}/update/hobees.apk');

  /// A downloaded update is deleted once it's been installed (or on the next start).
  static Future<void> _cleanup() async {
    try {
      final f = await _file();
      if (await f.exists()) await f.delete();
    } catch (_) {}
  }

  /// Downloads [r] into the app's own storage. Returns the file.
  static Future<File> download(Release r) async {
    final f = await _file();
    await f.parent.create(recursive: true);
    final c = client();
    progress.value = 0;
    try {
      final res = await c.send(http.Request('GET', Uri.parse(r.apkUrl))..headers['User-Agent'] = 'hobees-update');
      if (res.statusCode != 200) throw HttpException('Download answered ${res.statusCode}');
      final total = res.contentLength ?? r.size;
      final out = f.openWrite();
      var got = 0;
      try {
        await for (final chunk in res.stream.timeout(const Duration(seconds: 30))) {
          out.add(chunk);
          got += chunk.length;
          if (total > 0) progress.value = got / total;
        }
      } finally {
        await out.close();
      }
      if (r.size > 0 && got != r.size) throw const HttpException('Download was cut short');
      return f;
    } finally {
      c.close();
      progress.value = null;
    }
  }

  /// 'started' (Android's install screen opens), or 'permission' (Android's "Install unknown apps" switch opened
  /// instead: turn it on and tap Install again).
  static Future<String> install(File f) async => await _ch.invokeMethod<String>('install', {'path': f.path}) ?? 'started';

  /// How often coming back to Hobees checks again.
  static const recheckEvery = Duration(hours: 6);
  static DateTime? _checkedAt;
  static int _offered = 0;

  /// Test seams: whether Hobees is unlocked, on screen and allowed online; the waits between tries.
  @visibleForTesting
  static bool Function() ready = () => !AppLock.locked.value && AppActive.on.value && !NetGuard.paused;
  @visibleForTesting
  static Duration poll = const Duration(seconds: 2), retryAfter = const Duration(minutes: 1);
  /// Shows the offer (test seam).
  static void Function(Release r) offer = _offerBar;
  @visibleForTesting
  static void resetChecks({bool offered = true}) {
    _checkedAt = null;
    if (offered) _offered = 0;
  }

  /// On start and when you come back (at most every [recheckEvery]), when on: waits until Hobees is unlocked,
  /// on screen and allowed online, asks GitHub (once more a minute later if it didn't answer), and offers a
  /// newer build with a message that stays until you tap Update or close it.
  static Future<void> checkQuietly() async {
    if (!checkOnOpen.value) return;
    final last = _checkedAt;
    if (last != null && DateTime.now().difference(last) < recheckEvery) return;
    _checkedAt = DateTime.now(); // no second check while this one waits
    final until = DateTime.now().add(const Duration(minutes: 10));
    while (!ready()) {
      if (DateTime.now().isAfter(until)) {
        _checkedAt = null; // try again next time
        return;
      }
      await Future<void>.delayed(poll);
    }
    for (var attempt = 0; attempt < 2; attempt++) {
      try {
        final r = await latest();
        if (r != null && r.newer && r.build != _offered) {
          _offered = r.build;
          offer(r);
        }
        return;
      } catch (_) {
        if (attempt == 0) await Future<void>.delayed(retryAfter);
      }
    }
    _checkedAt = null; // GitHub didn't answer twice: the next start or return tries again
  }

  static void _offerBar(Release r) => messengerKey.currentState?.showSnackBar(SnackBar(
        content: Text('Hobees update available: ${r.title}'),
        duration: const Duration(days: 1), // stays until you tap Update or close it
        showCloseIcon: true,
        action: SnackBarAction(label: 'Update', onPressed: () {
          final c = navKey.currentContext;
          if (c != null) showUpdate(c, r);
        }),
      ));
}

String _mb(int bytes) => '${(bytes / (1 << 20)).toStringAsFixed(0)} MB';

/// "Check for updates": looks, then offers the update.
Future<void> checkForUpdates(BuildContext context) async {
  final m = ScaffoldMessenger.of(context);
  try {
    final r = await Updater.latest();
    if (!context.mounted) return;
    if (r == null || !r.newer) {
      m.showSnackBar(SnackBar(content: Text('Hobees is up to date ($appVersion, build ${buildNumber == 0 ? 'unknown' : buildNumber})')));
      return;
    }
    await showUpdate(context, r);
  } catch (e) {
    m.showSnackBar(SnackBar(content: Text('Couldn\'t check for updates: $e')));
  }
}

/// The update dialog: what's new, then download and install.
Future<void> showUpdate(BuildContext context, Release r) => showDialog<void>(
      context: context,
      builder: (c) => AlertDialog(
        title: Text(r.title),
        content: SingleChildScrollView(
          child: Text('${r.notes.isEmpty ? 'A newer build is available.' : r.notes}\n\n'
              'Download ${r.size > 0 ? _mb(r.size) : ''} and install? Your saved data stays.'),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c), child: const Text('Not now')),
          FilledButton(
            onPressed: () {
              Navigator.pop(c);
              _downloadAndInstall(context, r);
            },
            child: const Text('Download and install'),
          ),
        ],
      ),
    );

Future<void> _downloadAndInstall(BuildContext context, Release r) async {
  final m = ScaffoldMessenger.of(context);
  m.showSnackBar(const SnackBar(content: Text('Downloading the update…'), duration: Duration(seconds: 3)));
  try {
    final f = await Updater.download(r);
    final how = await Updater.install(f);
    if (how == 'permission') {
      m.showSnackBar(const SnackBar(
          content: Text('Allow "Install unknown apps" for Hobees, then come back and tap Update again.'), duration: Duration(seconds: 8)));
    }
  } catch (e) {
    m.showSnackBar(SnackBar(content: Text('Update failed: $e')));
  }
}

/// Settings → Updates.
class UpdateSettings extends StatelessWidget {
  const UpdateSettings({super.key});

  @override
  Widget build(BuildContext context) => Column(mainAxisSize: MainAxisSize.min, children: [
        ListTile(
          leading: const Icon(Icons.system_update),
          title: const Text('Check for updates'),
          subtitle: ValueListenableBuilder<double?>(
            valueListenable: Updater.progress,
            builder: (_, p, _) => Text(p != null
                ? 'Downloading… ${(p * 100).round()}%'
                : 'This is $appVersion, build ${buildNumber == 0 ? 'unknown' : buildNumber}. New builds come from GitHub ($releasesRepo).'),
          ),
          onTap: () => checkForUpdates(context),
        ),
        ValueListenableBuilder(
          valueListenable: Updater.checkOnOpen,
          builder: (_, on, _) => SwitchListTile(
            title: const Text('Check when Hobees opens'),
            subtitle: const Text('Asks GitHub for the latest release once per start. Nothing about you is sent.'),
            value: on,
            onChanged: (v) => Updater.checkOnOpen.value = v,
          ),
        ),
      ]);
}
