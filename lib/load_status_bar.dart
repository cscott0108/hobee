import 'dart:async';
import 'package:flutter/material.dart';
import 'age.dart';
import 'app_active.dart' show PageLoad;
import 'db.dart';
import 'following.dart';

/// A page's top-bar title with a small status line under it while the page loads: what it's doing, and how many
/// posts this update found newer than the top of the page (they go to the top; the "new posts" pill counts them)
/// and older (they slot in further down). The line hides a few seconds after the load ends; tap it for the full
/// text.
class LoadStatusBar extends StatefulWidget {
  final String source;
  /// The page title shown above the status line (smaller while the line shows).
  final Widget? title;
  const LoadStatusBar(this.source, {super.key, this.title});

  /// How long "Done · …" stays up. Test seam.
  @visibleForTesting
  static Duration linger = const Duration(seconds: 5);

  /// How often the counts are read again while loading. Test seam.
  @visibleForTesting
  static Duration every = const Duration(seconds: 2);

  @override
  State<LoadStatusBar> createState() => _LoadStatusBarState();
}

/// The bar's text. [newest]: the newest post's created_utc (seconds), for "newest 2h ago" once done.
@visibleForTesting
String loadStatusLine({
  required bool following,
  required bool busy,
  String? followingLine,
  required int newer,
  required int older,
  int newest = 0,
  DateTime? now,
}) {
  final counts = '+$newer newer · +$older older';
  if (busy) return '${following ? (followingLine ?? 'Updating…') : 'Loading posts…'} · $counts';
  if (following && (followingLine?.startsWith('Update stopped') ?? false)) return '$followingLine · $counts';
  final age = newer > 0 && newest > 0 ? shortAge(newest, now: now) : '';
  return 'Done · $counts${age.isEmpty ? '' : ' · newest ${age == 'now' ? 'just now' : '$age ago'}'}';
}

/// [line] shortened to fit the top bar, e.g. "Checking for newer posts: 246 of 319 · ~4 min left" →
/// "Checking 246/319 · ~4 min".
@visibleForTesting
String compactStatus(String line) => line
    .replaceAllMapped(RegExp(r'Checking for newer posts: (\d+) of (\d+)'), (m) => 'Checking ${m[1]}/${m[2]}')
    .replaceAllMapped(RegExp(r'All \d+ checked( · \d+ failed)? · adding older posts: (\d+) to go'),
        (m) => 'Adding older: ${m[2]} to go${m[1] ?? ''}')
    .replaceAll(' min left', ' min')
    .replaceAll(' · up to ~', ' · ≤');

class _LoadStatusBarState extends State<LoadStatusBar> {
  bool _busy = false, _shown = false;
  int _top = 0, _count0 = 0, _newer = 0, _older = 0, _newest = 0;
  Timer? _tick, _hide;

  bool get _following => isFollowing(widget.source);
  bool get _nowBusy =>
      _following ? FollowingRefresher.active.value == widget.source : PageLoad.loading.value.containsKey(widget.source);

  @override
  void initState() {
    super.initState();
    PageLoad.loading.addListener(_check);
    FollowingRefresher.active.addListener(_check);
    followingStatus.addListener(_changed);
    _check();
  }

  @override
  void dispose() {
    PageLoad.loading.removeListener(_check);
    FollowingRefresher.active.removeListener(_check);
    followingStatus.removeListener(_changed);
    _tick?.cancel();
    _hide?.cancel();
    super.dispose();
  }

  void _changed() {
    if (mounted && _following) setState(() {});
  }

  Future<void> _check() async {
    final b = _nowBusy;
    if (b && !_busy) {
      _busy = true;
      _hide?.cancel();
      final src = widget.source;
      _top = await Db.newest(src);
      _count0 = await Db.count(src);
      if (!mounted) return;
      setState(() {
        _shown = true;
        _newer = _older = 0;
      });
      _tick?.cancel();
      _tick = Timer.periodic(LoadStatusBar.every, (_) => _counts());
    } else if (!b && _busy) {
      _busy = false;
      _tick?.cancel();
      await _counts();
      if (!mounted) return;
      setState(() {});
      // An update that stopped stays up, so you see why.
      if (_following && (followingStatus.value?.startsWith('Update stopped') ?? false)) return;
      _hide = Timer(LoadStatusBar.linger, () {
        if (mounted) setState(() => _shown = false);
      });
    }
  }

  Future<void> _counts() async {
    final src = widget.source;
    final n = await Db.countNewer(src, _top);
    final c = await Db.count(src);
    final nw = await Db.newest(src);
    if (!mounted) return;
    setState(() {
      _newer = n;
      _older = (c - _count0 - n).clamp(0, 1 << 30);
      _newest = nw;
    });
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final text = loadStatusLine(
        following: _following, busy: _busy, followingLine: followingStatus.value, newer: _newer, older: _older, newest: _newest);
    final line = GestureDetector(
      onTap: () => ScaffoldMessenger.maybeOf(context)
        ?..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text(text))),
      child: Text(compactStatus(text),
          key: const Key('load-status'),
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(color: cs.onSurfaceVariant, fontSize: 11, height: 1.15, fontWeight: FontWeight.normal)),
    );
    final status = IgnorePointer(
      ignoring: !_shown,
      child: AnimatedOpacity(
        opacity: _shown ? 1 : 0,
        duration: const Duration(milliseconds: 220),
        child: AnimatedSize(
          duration: const Duration(milliseconds: 220),
          curve: Curves.easeOut,
          alignment: Alignment.topLeft,
          child: _shown ? line : const SizedBox(width: double.infinity),
        ),
      ),
    );
    final title = widget.title;
    if (title == null) return status;
    // The title shrinks a little while the line shows so both fit in the bar's height.
    return ClipRect(
      child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
        AnimatedDefaultTextStyle(
          style: DefaultTextStyle.of(context).style.copyWith(fontSize: _shown ? 16 : null, height: _shown ? 1.15 : null),
          duration: const Duration(milliseconds: 220),
          child: title,
        ),
        // Flexible: with large system fonts the line gets clipped rather than overflowing the bar.
        Flexible(child: status),
      ]),
    );
  }
}
