import 'dart:async';
import 'package:flutter/material.dart';
import 'age.dart';
import 'app_active.dart' show PageLoad;
import 'db.dart';
import 'following.dart';

/// The drop-down line under a page's top bar while it loads: what it's doing, and how many posts this update
/// found newer than the top of the page (they go to the top; the "new posts" pill counts them) and older (they
/// slot in further down). Hides a few seconds after the load ends.
class LoadStatusBar extends StatefulWidget {
  final String source;
  const LoadStatusBar(this.source, {super.key});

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
    return IgnorePointer(
      ignoring: !_shown,
      child: AnimatedSlide(
        offset: _shown ? Offset.zero : const Offset(0, -1),
        duration: const Duration(milliseconds: 220),
        curve: Curves.easeOut,
        child: AnimatedOpacity(
          opacity: _shown ? 1 : 0,
          duration: const Duration(milliseconds: 220),
          child: Material(
            color: cs.surfaceContainerHigh.withValues(alpha: 0.94),
            elevation: 2,
            borderRadius: const BorderRadius.vertical(bottom: Radius.circular(12)),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 6, 16, 7),
              child: Text(text, key: const Key('load-status'), style: TextStyle(color: cs.onSurface, fontSize: 12.5)),
            ),
          ),
        ),
      ),
    );
  }
}
