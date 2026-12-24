import 'package:flutter/material.dart';
import 'public_sources.dart' show KeepFresh, RedlibConfig;
import 'securdp.dart';

/// Settings for your own Redlib, reached through a SecuRDP app link. Shown while the preferred instance is one
/// (`http://127.0.0.1:<port>`).
class OwnRedlibTiles extends StatelessWidget {
  const OwnRedlibTiles({super.key});

  static const mediaWhy =
      'Off (default): post lists come through your Redlib; pictures and videos load straight from Reddit.\n\n'
      'On: Reddit\'s pictures and videos come through your Redlib and the SecuRDP tunnel as well.\n\n'
      'Why turn it on:\n'
      '• Privacy on Wi-Fi you don\'t trust: the network sees only the SecuRDP connection, not that you load '
      'Reddit\'s pictures.\n'
      '• Pictures keep loading while Wi-Fi safety has paused Hobees on an untrusted network (the tunnel is allowed).\n'
      '• If Reddit\'s picture servers ever block your connection, your home connection is used instead.\n\n'
      'Why leave it off:\n'
      '• Slower: every picture and video comes through your home internet\'s upload speed.\n'
      '• Far more requests from your home address to Reddit, which makes a Reddit limit or block more likely '
      '(and that would stop your post lists too).\n'
      '• Some videos may not play through Redlib.\n'
      '• Posts saved while it\'s on point at the tunnel: their pictures don\'t load while SecuRDP is disconnected '
      '(until the archive\'s copy replaces them).\n'
      '• RedGIFs, Imgur and other sites still load directly either way.';

  static const keepFreshLabel = {
    KeepFresh.favourites: 'Favourites',
    KeepFresh.rotation: 'Rotation',
    KeepFresh.all: 'All pages',
  };

  static const keepFreshText = {
    KeepFresh.favourites: 'Favourites: your 30 most-viewed pages, read back up to 6 listing pages each.',
    KeepFresh.rotation: 'Rotation: your favourites, plus about 40 more pages a pass, taking turns through your '
        'whole list.',
    KeepFresh.all: 'All pages: your favourites, then every other page until the pass is done or its time is up '
        '(the next pass carries on). Most requests from your home address.',
  };

  @override
  Widget build(BuildContext context) => ValueListenableBuilder(
        valueListenable: RedlibConfig.preferred,
        builder: (context, _, _) {
          if (!RedlibConfig.own) return const SizedBox.shrink();
          return Column(mainAxisSize: MainAxisSize.min, children: [
            ValueListenableBuilder(
              valueListenable: RedlibConfig.onlyOwn,
              builder: (_, on, _) => SwitchListTile(
                key: const Key('redlib-only-own'),
                title: const Text('Use only my Redlib'),
                subtitle: const Text('Never fall back to the public instances. When the SecuRDP link is down, '
                    'Hobees says "Secure path not connected" instead of going around it.'),
                value: on,
                onChanged: (v) {
                  RedlibConfig.onlyOwn.value = v;
                  RedlibConfig.save();
                },
              ),
            ),
            ValueListenableBuilder(
              valueListenable: RedlibConfig.mediaVia,
              builder: (_, on, _) => SwitchListTile(
                key: const Key('redlib-media'),
                title: const Text('Pictures and videos through my Redlib'),
                subtitle: Text(on
                    ? 'On: Reddit\'s pictures and videos come through the tunnel. Slower; tap ⓘ for the trade-offs.'
                    : 'Off: only post lists use the tunnel; pictures load straight from Reddit. Tap ⓘ for when to turn it on.'),
                secondary: IconButton(
                  key: const Key('redlib-media-why'),
                  tooltip: 'Why, and the trade-offs',
                  icon: const Icon(Icons.info_outline),
                  onPressed: () => showDialog<void>(
                    context: context,
                    builder: (ctx) => AlertDialog(
                      title: const Text('Pictures and videos through my Redlib'),
                      content: const SingleChildScrollView(child: Text(mediaWhy)),
                      actions: [TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Close'))],
                    ),
                  ),
                ),
                value: on,
                onChanged: (v) {
                  RedlibConfig.mediaVia.value = v;
                  RedlibConfig.save();
                },
              ),
            ),
            ValueListenableBuilder(
              valueListenable: RedlibConfig.keepFresh,
              builder: (_, k, _) => ListTile(
                key: const Key('redlib-keep-fresh'),
                leading: const Icon(Icons.autorenew),
                title: const Text('Keep fresh through my Redlib'),
                subtitle: Text('${keepFreshText[k]!}\n'
                    'Only while the archive is a few hours or more behind; at most one pass every 30 minutes.'),
                isThreeLine: true,
                trailing: DropdownButton<KeepFresh>(
                  value: k,
                  items: [for (final v in KeepFresh.values) DropdownMenuItem(value: v, child: Text(keepFreshLabel[v]!))],
                  onChanged: (v) {
                    if (v == null) return;
                    RedlibConfig.keepFresh.value = v;
                    RedlibConfig.save();
                  },
                ),
              ),
            ),
            ListenableBuilder(
              listenable: Listenable.merge([RedlibConfig.catchUpOnce, RedlibConfig.keepFresh]),
              builder: (_, _) {
                final on = RedlibConfig.catchUpOnce.value;
                return ListTile(
                  key: const Key('redlib-catch-up'),
                  leading: const Icon(Icons.fast_forward_outlined),
                  title: const Text('Catch up once'),
                  subtitle: Text(on
                      ? 'Waiting for the next pass: it checks every page, then goes back to '
                          '${keepFreshLabel[RedlibConfig.keepFresh.value]}. Pull to refresh to start it.'
                      : 'One pass through every page, then back to Keep fresh as set. Starts with the next refresh, '
                          'without the 30-minute wait.'),
                  trailing: on
                      ? TextButton(
                          key: const Key('redlib-catch-up-cancel'),
                          onPressed: () => RedlibConfig.setCatchUpOnce(false),
                          child: const Text('Cancel'),
                        )
                      : FilledButton.tonal(
                          key: const Key('redlib-catch-up-go'),
                          onPressed: () => RedlibConfig.setCatchUpOnce(true),
                          child: const Text('Catch up'),
                        ),
                );
              },
            ),
            ValueListenableBuilder(
              valueListenable: RedlibConfig.fastCatchUp,
              builder: (context, on, _) => SwitchListTile(
                key: const Key('redlib-fast'),
                secondary: const Icon(Icons.speed),
                title: const Text('Fast catch-up (3 s)'),
                subtitle: Text(on
                    ? 'On: 3 s between requests while your pages catch up and for Catch up once, 10 s once they have (5 s in the background). Turns itself off '
                        'if Reddit rate-limits your Redlib.'
                    : 'Off: 10 s between requests. Faster puts your Redlib server and home IP at risk.'),
                value: on,
                onChanged: (v) async {
                  if (v && !await _confirmFast(context)) return;
                  RedlibConfig.fastCatchUp.value = v;
                  await RedlibConfig.save();
                },
              ),
            ),
            ValueListenableBuilder(
              valueListenable: RedlibConfig.key,
              builder: (_, k, _) => ListTile(
                key: const Key('securdp-key'),
                leading: const Icon(Icons.key_outlined),
                title: Text(k == null ? 'SecuRDP key: none' : 'SecuRDP key: saved'),
                subtitle: const Text('Only needed when the app link is set to "Only apps I allow". SecuRDP asks you '
                    'before handing it out.'),
                trailing: k == null
                    ? TextButton(onPressed: () => _ask(context), child: const Text('Get key'))
                    : TextButton(onPressed: SecuRdp.clearKey, child: const Text('Remove')),
              ),
            ),
          ]);
        },
      );

  static const fastWarning =
      'Asking every 3 seconds puts your Redlib server and your home IP at risk of being shut out: Reddit may '
      'rate-limit or block your home address. That stops your Redlib (Hobees then has only the archive), and '
      'can affect Reddit for everything on your home network.\n\n'
      'To keep the risk down, Hobees:\n'
      '• uses 3 s only while your pages are catching up, and goes back to 10 s once they have (5 s in background checks, which have only 8 minutes);\n'
      '• at the first rate limit (HTTP 429), waits a minute, goes back to 10 s and turns this off;\n'
      '• stops at once when the SecuRDP link is down.';

  static Future<bool> _confirmFast(BuildContext context) async =>
      await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Fast catch-up?'),
          content: const SingleChildScrollView(child: Text(fastWarning)),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
            FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Turn on')),
          ],
        ),
      ) ??
      false;

  static Future<void> _ask(BuildContext context) async {
    final why = await SecuRdp.requestKey();
    if (!context.mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(why ?? 'SecuRDP key saved')));
  }
}
