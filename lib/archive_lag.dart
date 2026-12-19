import 'dart:async';
import 'dart:io' show Platform;
import 'package:flutter/material.dart';
import 'archive.dart';
import 'server_status.dart';

/// How far the Arctic Shift archive is behind Reddit, so a stale feed is blamed on the archive and not on Hobees.
///
/// It looks at the newest post the archive has from a few very busy public subreddits: those get new posts every
/// minute, so if even their newest post is hours old, the archive itself has stopped taking in new posts. Your own
/// pages being quiet never shows the notice.
class ArchiveLag {
  /// How old the archive's newest post is, or null when not known yet.
  static final behind = ValueNotifier<Duration?>(null);

  /// True after you close the notice; cleared once the archive catches up.
  static final dismissed = ValueNotifier<bool>(false);

  /// The notice shows when the archive is at least this far behind.
  static const threshold = Duration(hours: 3);

  /// Busy public subreddits used to measure the archive's freshness.
  static const probes = ['AskReddit', 'pics'];

  /// Checks at most this often.
  static Duration every = const Duration(minutes: 15);

  /// Off in tests unless a test turns it on (it goes to the network).
  @visibleForTesting
  static bool auto = !Platform.environment.containsKey('FLUTTER_TEST');

  /// Newest created_utc (seconds) the archive has for [sub], or null. Test seam.
  @visibleForTesting
  static Future<int?> Function(String sub) newestIn = _newestIn;

  static DateTime? _last;
  static Future<void>? _running;

  @visibleForTesting
  static void reset() {
    behind.value = null;
    dismissed.value = false;
    _last = null;
    _running = null;
  }

  static Future<int?> _newestIn(String sub) async {
    final rows = await Archive.recentPosts(sub: sub, limit: 1);
    final t = rows.isEmpty ? null : rows.first['created_utc'];
    return t is num ? t.toInt() : null;
  }

  /// Measures again unless it did so recently. Never throws.
  static Future<void> check({DateTime? now}) {
    if (!auto) return Future.value();
    final t = now ?? DateTime.now();
    if (_last != null && t.difference(_last!) < every) return _running ?? Future.value();
    _last = t;
    return _running = _measure(t);
  }

  static Future<void> _measure(DateTime now) async {
    var newest = 0;
    for (final s in probes) {
      try {
        final n = await newestIn(s);
        if (n != null && n > newest) newest = n;
      } catch (_) {
        // A busy or unreachable archive tells us nothing about its freshness.
      }
    }
    if (newest == 0) return;
    final d = now.difference(DateTime.fromMillisecondsSinceEpoch(newest * 1000));
    behind.value = d.isNegative ? Duration.zero : d;
    if (d < threshold) dismissed.value = false;
  }
}

/// "5 hours", "1 hour", "1.1 days".
String lagText(Duration d) {
  if (d.inHours < 24) {
    final h = d.inHours < 1 ? 1 : d.inHours;
    return h == 1 ? '1 hour' : '$h hours';
  }
  return '${(d.inMinutes / 1440).toStringAsFixed(1)} days';
}

/// The note at the top of a feed while the archive is behind. Close it with ✕; it comes back only after the
/// archive has caught up and fallen behind again.
class ArchiveLagNotice extends StatelessWidget {
  const ArchiveLagNotice({super.key});
  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: Listenable.merge([ArchiveLag.behind, ArchiveLag.dismissed]),
        builder: (context, _) {
          final d = ArchiveLag.behind.value;
          if (d == null || d < ArchiveLag.threshold || ArchiveLag.dismissed.value) return const SizedBox.shrink();
          final cs = Theme.of(context).colorScheme;
          return Padding(
            padding: const EdgeInsets.fromLTRB(8, 6, 8, 2),
            child: Material(
              key: const Key('archive-lag'),
              color: cs.tertiaryContainer.withValues(alpha: 0.9),
              borderRadius: BorderRadius.circular(12),
              clipBehavior: Clip.antiAlias,
              child: InkWell(
                onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const ServerStatusScreen())),
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(12, 8, 4, 8),
                  child: Row(children: [
                    Icon(Icons.cloud_off, size: 20, color: cs.onTertiaryContainer),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        'No new posts from the archive (Arctic Shift) in ${lagText(d)}. '
                        'The delay is on its side, not Hobees; newer posts appear once it catches up. Tap for server status.',
                        style: TextStyle(color: cs.onTertiaryContainer, fontSize: 13),
                      ),
                    ),
                    IconButton(
                      tooltip: 'Close',
                      icon: Icon(Icons.close, size: 18, color: cs.onTertiaryContainer),
                      onPressed: () => ArchiveLag.dismissed.value = true,
                    ),
                  ]),
                ),
              ),
            ),
          );
        },
      );
}
