import 'background.dart';
import 'following.dart';
import 'pace_ui.dart';
import 'updater.dart';
import 'follows.dart';
import 'follows_ui.dart';
import 'dedupe.dart';
import 'masonry.dart';
import 'filters.dart';
import 'viewed.dart';
import 'crash_log.dart';
import 'player.dart';
import 'screen_awake.dart';
import 'app_lock_ui.dart';
import 'hide_gestures.dart';
import 'clean.dart';
import 'clean_image.dart';
import 'saved.dart';
import 'saved_ui.dart';
import 'net_ui.dart';
import 'own_redlib_ui.dart';
import 'reddit_login.dart';
import 'package:flutter/material.dart';
import 'glass.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'archive.dart';
import 'public_sources.dart';
import 'server_status.dart';
import 'auth.dart';
import 'db.dart';
import 'main.dart';
import 'models.dart';

Future<String?> askClientId(BuildContext context) async {
  final c = TextEditingController(text: Auth.i.clientId ?? '');
  return showDialog<String>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: const Text('Reddit client ID'),
      content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
        const Text('Create an "installed app" at reddit.com/prefs/apps with redirect URI:\nredditgallery://auth\nthen paste its client ID here.',
            style: TextStyle(fontSize: 13)),
        const SizedBox(height: 12),
        TextField(controller: c, autofocus: true, decoration: const InputDecoration(border: OutlineInputBorder(), labelText: 'Client ID')),
      ]),
      actions: [
        TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
        FilledButton(onPressed: () => Navigator.pop(ctx, c.text.trim()), child: const Text('Save')),
      ],
    ),
  );
}

Future<void> startLogin(BuildContext context) async {
  if (Auth.i.clientId == null) {
    final id = await askClientId(context);
    if (id == null || id.isEmpty) return;
    await Auth.i.setClientId(id);
  }
  await Auth.i.login();
}

class SettingsScreen extends StatefulWidget {
  const SettingsScreen({super.key});
  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  @override
  void initState() {
    super.initState();
    Auth.i.addListener(_r);
  }

  void _r() => mounted ? setState(() {}) : null;
  @override
  void dispose() {
    Auth.i.removeListener(_r);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final a = Auth.i;
    return Scaffold(
      extendBodyBehindAppBar: true,
      backgroundColor: Colors.transparent,
      appBar: AppBar(flexibleSpace: const GlassBar(), title: const Text('Settings')),
      body: ListView(padding: bodyPadding(context, h: 0, v: 0), children: [
        const _Head('Updates', Icons.system_update),
        const UpdateSettings(),
        const _Head('Privacy and security', Icons.shield_outlined),
        const AppLockSettings(),
        const NetworkSettingsTile(),
        ValueListenableBuilder(
          valueListenable: HideGestures.sensors,
          builder: (_, sensors, _) => Column(mainAxisSize: MainAxisSize.min, children: [
            if (sensors['accelerometer'] ?? true)
              ValueListenableBuilder(
                valueListenable: HideGestures.flip,
                builder: (_, on, _) => SwitchListTile(
                  key: const Key('hide-flip'),
                  secondary: const Icon(Icons.screen_rotation_alt_outlined),
                  title: const Text('Flip face down to hide'),
                  subtitle: const Text('Laying the phone face down sends Hobees to the background, locked if the app lock is on.'),
                  value: on,
                  onChanged: (v) => HideGestures.flip.value = v,
                ),
              ),
            if ((sensors['accelerometer'] ?? true))
              _HideDelay(key: const Key('hide-flip-delay'), on: HideGestures.flip, tenths: HideGestures.flipTenths, what: 'Face down for'),
            if (sensors['light'] ?? true)
              ValueListenableBuilder(
                valueListenable: HideGestures.dark,
                builder: (_, on, _) => SwitchListTile(
                  key: const Key('hide-dark'),
                  secondary: const Icon(Icons.dark_mode_outlined),
                  title: const Text('Hide when covered and dark'),
                  subtitle: Text((sensors['proximity'] ?? true)
                      ? 'In a pocket or under your hand (dark and something close to the screen), not just a dim room.'
                      : 'When the light sensor reads almost no light.'),
                  value: on,
                  onChanged: (v) => HideGestures.dark.value = v,
                ),
              ),
            if ((sensors['light'] ?? true))
              _HideDelay(key: const Key('hide-dark-delay'), on: HideGestures.dark, tenths: HideGestures.darkTenths, what: 'Covered and dark for'),
          ]),
        ),
        const _Head('Following and background refresh', Icons.sync),
        ListTile(
          leading: const Icon(Icons.playlist_add_check),
          title: const Text('Following lists'),
          subtitle: const Text('Import subreddits and users into profiles, to browse them without logging in.'),
          onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const FollowsScreen())),
        ),
        ValueListenableBuilder(
          valueListenable: BackgroundRefresh.enabled,
          builder: (_, on, _) => Column(mainAxisSize: MainAxisSize.min, children: [
            SwitchListTile(
              key: const Key('bg-refresh'),
              secondary: const Icon(Icons.update),
              title: const Text('Background refresh'),
              subtitle: const Text('Keeps the Following profile up to date while Hobees is closed. Android picks the exact time, so it is not live.'),
              value: on,
              onChanged: (v) => BackgroundRefresh.enabled.value = v,
            ),
            if (on) ...[
              ValueListenableBuilder(
                valueListenable: BackgroundRefresh.wifiOnly,
                builder: (_, w, _) => CheckboxListTile(
                  contentPadding: const EdgeInsets.only(left: 72, right: 16),
                  dense: true,
                  title: const Text('Only on Wi-Fi'),
                  value: w,
                  onChanged: (v) => BackgroundRefresh.wifiOnly.value = v ?? true,
                ),
              ),
              ValueListenableBuilder(
                valueListenable: BackgroundRefresh.chargingOnly,
                builder: (_, c, _) => CheckboxListTile(
                  contentPadding: const EdgeInsets.only(left: 72, right: 16),
                  dense: true,
                  title: const Text('Only while charging'),
                  value: c,
                  onChanged: (v) => BackgroundRefresh.chargingOnly.value = v ?? false,
                ),
              ),
              ValueListenableBuilder(
                valueListenable: BackgroundRefresh.everyMinutes,
                builder: (_, m, _) => ListTile(
                  contentPadding: const EdgeInsets.only(left: 72, right: 16),
                  dense: true,
                  title: const Text('How often'),
                  trailing: DropdownButton<int>(
                    value: m,
                    items: [for (final c in BackgroundRefresh.choices) DropdownMenuItem(value: c, child: Text(c < 60 ? 'Every $c min' : 'Every ${c ~/ 60} h'))],
                    onChanged: (v) => BackgroundRefresh.everyMinutes.value = v ?? 60,
                  ),
                ),
              ),
              ListenableBuilder(
                listenable: Listenable.merge([BackgroundRefresh.listId, FollowStore.version]),
                builder: (_, _) => FutureBuilder(
                  future: FollowStore.profiles(),
                  builder: (_, s) {
                    final ps = s.data ?? const <Profile>[];
                    final id = BackgroundRefresh.listId.value;
                    return ListTile(
                      contentPadding: const EdgeInsets.only(left: 72, right: 16),
                      dense: true,
                      title: const Text('List to refresh'),
                      trailing: DropdownButton<int?>(
                        key: const Key('bg-list'),
                        value: ps.any((p) => p.id == id) ? id : null,
                        items: [
                          const DropdownMenuItem<int?>(value: null, child: Text('Shown in Following')),
                          for (final p in ps) DropdownMenuItem<int?>(value: p.id, child: Text(p.name)),
                        ],
                        onChanged: (v) => BackgroundRefresh.listId.value = v,
                      ),
                    );
                  },
                ),
              ),
              FutureBuilder(
                future: SharedPreferences.getInstance().then((sp) async {
                  await sp.reload(); // the background task saves it from its own engine
                  return BackgroundRefresh.lastRunText(sp);
                }),
                builder: (_, s) => ListTile(
                  key: const Key('bg-last-run'),
                  contentPadding: const EdgeInsets.only(left: 72, right: 16),
                  dense: true,
                  subtitle: Text(s.data ?? 'No background run yet'),
                ),
              ),
            ],
          ]),
        ),
        ValueListenableBuilder(
          valueListenable: Following.twoAtATime,
          builder: (_, on, _) => SwitchListTile(
            key: const Key('two-at-a-time'),
            secondary: const Icon(Icons.speed),
            title: const Text('Faster Following updates'),
            subtitle: const Text('Asks the archive for two lists at once. Goes back to one at a time for a while whenever the archive says to slow down.'),
            value: on,
            onChanged: Following.setTwoAtATime,
          ),
        ),
        ValueListenableBuilder(
          valueListenable: Following.nightHour,
          builder: (_, h, _) => ListTile(
            leading: const Icon(Icons.bedtime_outlined),
            title: const Text('Check quiet pages at'),
            subtitle: const Text('Pages with no new post for a month or more are checked once a day or less. Their checks wait for this hour, so daytime runs go to active pages.'),
            trailing: DropdownButton<int>(
              key: const Key('night-hour'),
              value: h,
              items: [for (var i = 0; i < 24; i++) DropdownMenuItem(value: i, child: Text(Following.hourLabel(i)))],
              onChanged: (v) => Following.setNightHour(v ?? 4),
            ),
          ),
        ),
        const PaceLogTile(),
        const _Head('Viewing', Icons.photo_outlined),
        ValueListenableBuilder(
          valueListenable: themeMode,
          builder: (_, m, _) => ListTile(
            leading: const Icon(Icons.dark_mode),
            title: const Text('Theme'),
            trailing: SegmentedButton<ThemeMode>(
              showSelectedIcon: false,
              segments: const [
                ButtonSegment(value: ThemeMode.system, label: Text('Auto')),
                ButtonSegment(value: ThemeMode.light, label: Text('Light')),
                ButtonSegment(value: ThemeMode.dark, label: Text('Dark')),
              ],
              selected: {m},
              onSelectionChanged: (s) async {
                themeMode.value = s.first;
                (await SharedPreferences.getInstance()).setInt('theme', s.first.index);
              },
            ),
          ),
        ),
        ValueListenableBuilder(
          valueListenable: originalShapeGrid,
          builder: (_, on, _) => SwitchListTile(
            title: const Text('Grid: original shape'),
            subtitle: const Text('Tiles keep the shape of each picture. Off: square tiles.'),
            value: on,
            onChanged: (v) => originalShapeGrid.value = v,
          ),
        ),
        ValueListenableBuilder(
          valueListenable: originalQuality,
          builder: (_, on, _) => SwitchListTile(
            title: const Text('Original quality'),
            subtitle: const Text('Viewer and downloads use the original upload (i.redd.it / imgur original) instead of Reddit\'s resized preview. Grid thumbnails stay small.'),
            value: on,
            onChanged: (v) => originalQuality.value = v,
          ),
        ),
        ValueListenableBuilder(
          valueListenable: prefetchAhead,
          builder: (_, on, _) => SwitchListTile(
            title: const Text('Load next pictures ahead'),
            subtitle: const Text('The viewer loads the next two pictures while you look at one, so swiping is instant. Uses more memory.'),
            value: on,
            onChanged: (v) => prefetchAhead.value = v,
          ),
        ),
        ValueListenableBuilder(
          valueListenable: cleanJpegs,
          builder: (_, on, _) => SwitchListTile(
            title: const Text('Clean up compression'),
            subtitle: const Text('Reddit squashes pictures. This smooths out the blocky patches and bleeding reds in the viewer and in saved pictures, without touching real detail.'),
            value: on,
            onChanged: (v) => cleanJpegs.value = v,
          ),
        ),
        ValueListenableBuilder(
          valueListenable: ScreenAwake.mode,
          builder: (_, m, _) => Column(children: [
            ListTile(
              key: const Key('awake-mode'),
              title: const Text('Keep screen on'),
              subtitle: const Text('Playing videos always keep it on. While viewing: also pictures in the viewer. Everywhere: whenever Hobees is open.'),
              trailing: DropdownButton<AwakeMode>(
                value: m,
                items: const [
                  DropdownMenuItem(value: AwakeMode.off, child: Text('Off')),
                  DropdownMenuItem(value: AwakeMode.viewer, child: Text('While viewing')),
                  DropdownMenuItem(value: AwakeMode.everywhere, child: Text('Everywhere')),
                ],
                onChanged: (v) => ScreenAwake.mode.value = v ?? AwakeMode.off,
              ),
            ),
            if (m != AwakeMode.off)
              ValueListenableBuilder(
                valueListenable: ScreenAwake.idleMinutes,
                builder: (_, n, _) => ListTile(
                  contentPadding: const EdgeInsets.only(left: 32, right: 16),
                  dense: true,
                  title: const Text('Let it turn off after no touch for'),
                  trailing: DropdownButton<int>(
                    value: n,
                    items: [for (final c in ScreenAwake.idleChoices) DropdownMenuItem(value: c, child: Text(c == 0 ? 'No limit' : '$c min'))],
                    onChanged: (v) => ScreenAwake.idleMinutes.value = v ?? 0,
                  ),
                ),
              ),
          ]),
        ),
        const _Head('Videos', Icons.smart_display_outlined),
        ValueListenableBuilder(
          valueListenable: VideoPrefs.startMuted,
          builder: (_, on, _) => SwitchListTile(
            title: const Text('Start videos muted'),
            subtitle: const Text('Off: videos play with sound. The mute button in the player remembers your pick.'),
            value: on,
            onChanged: (v) => VideoPrefs.startMuted.value = v,
          ),
        ),
        ValueListenableBuilder(
          valueListenable: VideoPrefs.startPaused,
          builder: (_, on, _) => SwitchListTile(
            key: const Key('video-start-paused'),
            title: const Text('Start videos paused'),
            subtitle: const Text('Swiping to a video shows its first frame; tap play to start it.'),
            value: on,
            onChanged: (v) => VideoPrefs.startPaused.value = v,
          ),
        ),
        ValueListenableBuilder(
          valueListenable: VideoPrefs.mixAudio,
          builder: (_, on, _) => SwitchListTile(
            key: const Key('video-mix-audio'),
            title: const Text("Don't pause other audio"),
            subtitle: const Text('Music or podcasts keep playing while a video plays over them. Muted videos never pause them.'),
            value: on,
            onChanged: (v) => VideoPrefs.mixAudio.value = v,
          ),
        ),
        const _Head('Downloads', Icons.download_outlined),
        const SavedGalleryTile(),
        ValueListenableBuilder(
          valueListenable: saveTo,
          builder: (_, to, _) => ListTile(
            key: const Key('save-to'),
            title: const Text('Save downloads to'),
            subtitle: Text(to == SaveTo.hobees
                ? 'Private: only Hobees can see them. Uninstalling Hobees or clearing its data deletes them, so export what you want to keep.'
                : "Pictures / Movies, so they show in the phone's gallery app."),
            trailing: DropdownButton<SaveTo>(
              value: to,
              items: const [
                DropdownMenuItem(value: SaveTo.hobees, child: Text('Hobees gallery')),
                DropdownMenuItem(value: SaveTo.phone, child: Text('Phone gallery')),
              ],
              onChanged: (v) => saveTo.value = v ?? SaveTo.hobees,
            ),
          ),
        ),
        ValueListenableBuilder(
          valueListenable: saveOriginalBytes,
          builder: (_, on, _) => SwitchListTile(
            title: const Text('Save the original file'),
            subtitle: const Text('Off: pictures save as a cleaned up PNG. On: you get the exact file Reddit sent, smaller but with the blocks.'),
            value: on,
            onChanged: (v) => saveOriginalBytes.value = v,
          ),
        ),
        ValueListenableBuilder(
          valueListenable: cleanDownloads,
          builder: (_, on, _) => SwitchListTile(
            title: const Text('Clean downloads (remove metadata)'),
            subtitle: const Text('Strips EXIF, GPS, XMP, IPTC and comments from saved pictures. Files get a plain timestamp name. Nothing is added.'),
            value: on,
            onChanged: (v) => cleanDownloads.value = v,
          ),
        ),
        const _Head('Content filters', Icons.filter_alt_outlined),
        const ListTile(dense: true, subtitle: Text('All off by default, so nothing is hidden.')),
        ValueListenableBuilder(
          valueListenable: hideAdult,
          builder: (_, on, _) => SwitchListTile(
            title: const Text('Hide 18+ posts'),
            subtitle: const Text('Hides posts, subreddits and profiles marked 18+.'),
            value: on,
            onChanged: (v) => hideAdult.value = v,
          ),
        ),
        ValueListenableBuilder(
          valueListenable: Viewed.hide,
          builder: (_, on, _) => SwitchListTile(
            title: const Text('Hide viewed users'),
            subtitle: const Text('Subreddit results skip people whose profile you already opened.'),
            value: on,
            onChanged: (v) => Viewed.hide.value = v,
          ),
        ),
        ValueListenableBuilder(
          valueListenable: hideDupesDeep,
          builder: (_, on, _) => SwitchListTile(
            title: const Text('Collapse duplicates in Deep Search'),
            subtitle: const Text('Shows one tile for reposts of the same picture.'),
            value: on,
            onChanged: (v) => hideDupesDeep.value = v,
          ),
        ),
        ValueListenableBuilder(
          valueListenable: videoFrameHashing,
          builder: (_, on, _) => SwitchListTile(
            title: const Text('Compare video frames'),
            subtitle: ValueListenableBuilder(
              valueListenable: Dedupe.frameStats,
              builder: (_, st, _) => Text('Finds re-uploaded videos by checking 4 frames of each video you scroll past. Uses extra data; off by default.'
                  '${on && st.$1 + st.$2 > 0 ? '\nThis session: ${st.$1} checked, ${st.$2} failed.' : ''}'),
            ),
            value: on,
            onChanged: (v) => videoFrameHashing.value = v,
          ),
        ),
        ValueListenableBuilder(
          valueListenable: hideGone,
          builder: (_, on, _) => SwitchListTile(
            title: const Text('Hide gone pictures'),
            subtitle: const Text('Deep Search and Following skip tiles whose picture was deleted.'),
            value: on,
            onChanged: (v) => hideGone.value = v,
          ),
        ),
        ValueListenableBuilder(
          valueListenable: hideRemoved,
          builder: (_, on, _) => SwitchListTile(
            title: const Text('Hide removed posts'),
            subtitle: const Text('Skips posts removed or deleted from Reddit: marked so by the archive, or no longer in Reddit’s newest listing. Choosing the Removed chip still shows them.'),
            value: on,
            onChanged: (v) => hideRemoved.value = v,
          ),
        ),
        const _Head('Sources and login', Icons.cloud_outlined),
        ListTile(
          leading: const Icon(Icons.key),
          title: const Text('Reddit client ID'),
          subtitle: Text(a.clientId ?? 'Not set. Tap to paste'),
          onTap: () async {
            final id = await askClientId(context);
            if (id != null) await a.setClientId(id);
          },
        ),
        ListTile(
          leading: const Icon(Icons.person),
          title: Text(a.loggedIn ? 'Logged in as u/${a.username ?? '…'}' : 'Not logged in'),
          trailing: a.loggedIn
              ? TextButton(onPressed: () => a.logout(), child: const Text('Log out'))
              : FilledButton(onPressed: () => startLogin(context), child: const Text('Log in')),
        ),
        if (a.lastError != null) ListTile(title: Text(a.lastError!, style: const TextStyle(color: accent))),
        if (!a.loggedIn) const RedditSessionSettings(),
        const Padding(padding: EdgeInsets.fromLTRB(16, 12, 16, 0), child: Text('Deep profile archives (drag to reorder)', style: TextStyle(fontWeight: FontWeight.w600))),
        ValueListenableBuilder(
          valueListenable: ArchiveConfig.order,
          builder: (_, order, _) => ValueListenableBuilder(
            valueListenable: ArchiveConfig.enabled,
            builder: (_, en, _) => ReorderableListView(
              shrinkWrap: true,
              physics: const NeverScrollableScrollPhysics(),
              buildDefaultDragHandles: false,
              onReorderItem: (a, b) {
                final l = [...order];
                l.insert(b, l.removeAt(a));
                ArchiveConfig.order.value = l;
                ArchiveConfig.save();
              },
              children: [
                for (var i = 0; i < order.length; i++)
                  SwitchListTile(
                    key: ValueKey(order[i]),
                    secondary: ReorderableDragStartListener(index: i, child: const Icon(Icons.drag_handle)),
                    title: Text(archiveLabels[order[i]]!),
                    subtitle: Text(order[i] == ArchiveProvider.pullpush ? 'api.pullpush.io (needs a paid key now)' : 'arctic-shift.photon-reddit.com'),
                    value: en.contains(order[i]),
                    onChanged: (v) {
                      final s = {...en};
                      v ? s.add(order[i]) : s.remove(order[i]);
                      ArchiveConfig.enabled.value = s;
                      ArchiveConfig.save();
                    },
                  ),
              ],
            ),
          ),
        ),
        ValueListenableBuilder(
          valueListenable: ArchiveConfig.pullpushKey,
          builder: (_, k, _) => ListTile(
            leading: const Icon(Icons.key_outlined),
            title: const Text('PullPush API key (optional)'),
            subtitle: Text(k.isEmpty ? 'Not set. PullPush blocks free API traffic; add a paid key here.' : 'Set (sent only to api.pullpush.io)'),
            onTap: () async {
              final c = TextEditingController(text: k);
              final v = await showDialog<String>(context: context, builder: (ctx) => AlertDialog(
                title: const Text('PullPush API key'),
                content: TextField(controller: c, obscureText: true, decoration: const InputDecoration(border: OutlineInputBorder(), labelText: 'Key (leave empty to remove)')),
                actions: [
                  TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
                  FilledButton(onPressed: () => Navigator.pop(ctx, c.text), child: const Text('Save')),
                ],
              ));
              if (v != null) await ArchiveConfig.setPullpushKey(v);
            },
          ),
        ),
        ListTile(
          leading: const Icon(Icons.network_check),
          title: const Text('Test archives'),
          subtitle: const Text('Ping PullPush and Arctic Shift and show the HTTP result'),
          onTap: () async {
            showDialog(context: context, builder: (ctx) => AlertDialog(
              title: const Text('Archive test'),
              content: FutureBuilder<List<String>>(
                future: Archive.test(),
                builder: (_, f) => f.hasData
                    ? SingleChildScrollView(child: SelectableText(f.data!.join('\n\n'), style: const TextStyle(fontSize: 12, fontFamily: 'monospace')))
                    : const SizedBox(height: 64, child: Center(child: CircularProgressIndicator())),
              ),
              actions: [TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Close'))],
            ));
          },
        ),
        const ListTile(dense: true, title: Text('No-login public sources (Deep Search)'),
            subtitle: Text('Used when logged out, with the archives: Reddit JSON → Reddit RSS → Redlib. Skipped for 20 minutes when Reddit blocks them. Merged by post id.')),
        ValueListenableBuilder(
          valueListenable: RedlibConfig.rssEnabled,
          builder: (_, on, _) => SwitchListTile(
            title: const Text('Reddit RSS feed'),
            subtitle: const Text('reddit.com/user/NAME/submitted/.rss: latest posts with images'),
            value: on,
            onChanged: (v) { RedlibConfig.rssEnabled.value = v; RedlibConfig.save(); },
          ),
        ),
        ValueListenableBuilder(
          valueListenable: RedlibConfig.enabled,
          builder: (_, on, _) => SwitchListTile(
            title: const Text('Redlib instances'),
            subtitle: const Text('Public Reddit front-ends; tries the next instance if one fails'),
            value: on,
            onChanged: (v) { RedlibConfig.enabled.value = v; RedlibConfig.save(); },
          ),
        ),
        ValueListenableBuilder(
          valueListenable: RedlibConfig.preferred,
          builder: (_, cur, _) => ListTile(
            leading: const Icon(Icons.dns_outlined),
            title: const Text('Preferred Redlib instance'),
            subtitle: Text(cur),
            onTap: () async {
              final c = TextEditingController(text: cur);
              final v = await showDialog<String>(context: context, builder: (ctx) => AlertDialog(
                title: const Text('Redlib instance'),
                // Scrolls, so the text box stays above the keyboard.
                content: SingleChildScrollView(
                  child: Column(mainAxisSize: MainAxisSize.min, children: [
                    for (final d in RedlibConfig.defaults)
                      ListTile(dense: true, title: Text(d), onTap: () => Navigator.pop(ctx, d)),
                    TextField(controller: c, decoration: const InputDecoration(border: OutlineInputBorder(), labelText: 'Custom https://… URL',
                        helperText: 'Your own Redlib through a SecuRDP app link: http://127.0.0.1:<port>', helperMaxLines: 2)),
                  ]),
                ),
                actions: [
                  TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
                  FilledButton(onPressed: () => Navigator.pop(ctx, c.text), child: const Text('Save')),
                ],
              ));
              if (v != null && RedlibConfig.validInstance(v)) {
                RedlibConfig.preferred.value = v.trim().replaceAll(RegExp(r'/+$'), '');
                await RedlibConfig.save();
              }
            },
          ),
        ),
        const OwnRedlibTiles(),
        const _Head('Troubleshooting', Icons.build_outlined),
        ListTile(
          key: const Key('server-status'),
          leading: const Icon(Icons.dns_outlined),
          title: const Text('Server status'),
          subtitle: const Text('Checks each archive, Reddit and Redlib server once, and shows your connection and VPN.'),
          onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const ServerStatusScreen())),
        ),
        ListTile(
          leading: const Icon(Icons.bug_report_outlined),
          title: const Text('Crash log'),
          subtitle: const Text('Errors saved on this phone. View or copy to share.'),
          onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const CrashLogScreen())),
        ),
        ListTile(
          leading: const Icon(Icons.healing_outlined),
          title: const Text('Safe mode: reset search state'),
          subtitle: const Text('Clears saved searches, filters and dates if something keeps breaking. Posts, history and settings stay.'),
          onTap: () async {
            await resetSearchState();
            if (context.mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Search state reset')));
          },
        ),
        ValueListenableBuilder(
          valueListenable: Viewed.names,
          builder: (_, v, _) => ListTile(
            leading: const Icon(Icons.visibility_off_outlined),
            title: const Text('Clear viewed users'),
            subtitle: Text(v.isEmpty ? 'No viewed users. Profiles opened from subreddit results get hidden there.' : '${v.length} hidden from subreddit results'),
            onTap: v.isEmpty ? null : () {
              Viewed.clear();
              ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Viewed users cleared')));
            },
          ),
        ),
        ListTile(
          leading: const Icon(Icons.delete_outline),
          title: const Text('Clear cached posts'),
          onTap: () async {
            await Db.clearAll();
            if (context.mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Cache cleared')));
          },
        ),
        const Divider(),
        const ListTile(
          leading: Icon(Icons.info_outline),
          title: Text('Hobee $appVersion'),
          subtitle: Text('No ads, no analytics, no tracking. Downloads go to Pictures and Movies.'),
        ),
      ]),
    );
  }
}

/// A section title in Settings.
class _Head extends StatelessWidget {
  final String title;
  final IconData icon;
  const _Head(this.title, this.icon);
  @override
  Widget build(BuildContext context) {
    final c = Theme.of(context).colorScheme.primary;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 24, 16, 4),
      child: Row(children: [
        Icon(icon, size: 18, color: c),
        const SizedBox(width: 10),
        Text(title, style: Theme.of(context).textTheme.titleSmall?.copyWith(color: c, fontWeight: FontWeight.w600)),
      ]),
    );
  }
}

/// How long a hide gesture must last before Hobees hides: 0.1 to 1.0 s in 0.1 s steps (shown while it's on).
class _HideDelay extends StatelessWidget {
  final ValueNotifier<bool> on;
  final ValueNotifier<int> tenths;
  final String what;
  const _HideDelay({super.key, required this.on, required this.tenths, required this.what});
  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: Listenable.merge([on, tenths]),
        builder: (_, _) => !on.value
            ? const SizedBox.shrink()
            : Padding(
                padding: const EdgeInsets.only(left: 72, right: 16),
                child: Row(children: [
                  Text('$what ${(tenths.value / 10).toStringAsFixed(1)} s', style: const TextStyle(fontSize: 13)),
                  Expanded(
                    child: Slider(
                      value: tenths.value.toDouble(), min: 1, max: 10, divisions: 9,
                      label: '${(tenths.value / 10).toStringAsFixed(1)} s',
                      onChanged: (v) => tenths.value = v.round(),
                    ),
                  ),
                ]),
              ),
      );
}
