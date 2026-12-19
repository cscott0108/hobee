import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart' show Ticker, TickerCallback, TickerProvider;
import 'age.dart';
import 'app_active.dart' show PageLoad;
import 'archive_lag.dart';
import 'db.dart';
import 'following.dart';

/// A page's loading progress for the drop-down bar between its title row and its search bar: what it's doing,
/// and how many posts this update found newer than the top of the page (they go to the top; the "new posts" pill
/// counts them) and older (they slot in further down). [extent] grows from 0 to [height] when loading starts and
/// shrinks back a few seconds after it ends; the page's top bar grows with it, so nothing is covered.
class LoadStatus extends ChangeNotifier implements TickerProvider {
  final String source;

  /// Height of the open bar.
  static const double height = 30;

  /// How long "Done · …" stays up. Test seam.
  @visibleForTesting
  static Duration linger = const Duration(seconds: 5);

  /// How often the counts are read again while loading. Test seam.
  @visibleForTesting
  static Duration every = const Duration(seconds: 2);

  late final AnimationController _anim =
      AnimationController(vsync: this, duration: const Duration(milliseconds: 220))..addListener(notifyListeners);
  bool _busy = false, _shown = false, _disposed = false;
  int _top = 0, _count0 = 0, _newer = 0, _older = 0, _newest = 0;
  Timer? _tick, _hide;

  LoadStatus(this.source) {
    PageLoad.loading.addListener(_check);
    FollowingRefresher.active.addListener(_check);
    followingStatus.addListener(_changed);
    _check();
  }

  @override
  Ticker createTicker(TickerCallback onTick) => Ticker(onTick, debugLabel: 'load-status');

  /// How much of the bar shows now (0 to [height]).
  double get extent => Curves.easeOut.transform(_anim.value) * height;
  bool get shown => _shown;

  /// The full line; the bar shows [compactStatus] of it.
  String get text => loadStatusLine(
      following: _following, busy: _busy, followingLine: followingStatus.value, newer: _newer, older: _older, newest: _newest);

  bool get _following => isFollowing(source);
  bool get _nowBusy =>
      _following ? FollowingRefresher.active.value == source : PageLoad.loading.value.containsKey(source);

  void _show(bool on) {
    if (_disposed || _shown == on) return;
    _shown = on;
    on ? _anim.forward() : _anim.reverse();
    notifyListeners();
  }

  void _changed() {
    if (!_disposed && _following) notifyListeners();
  }

  Future<void> _check() async {
    final b = _nowBusy;
    if (b && !_busy) {
      _busy = true;
      _hide?.cancel();
      _top = await Db.newest(source);
      _count0 = await Db.count(source);
      if (_disposed) return;
      _newer = _older = 0;
      _show(true);
      notifyListeners();
      _tick?.cancel();
      _tick = Timer.periodic(LoadStatus.every, (_) => _counts());
    } else if (!b && _busy) {
      _busy = false;
      _tick?.cancel();
      await _counts();
      if (_disposed) return;
      notifyListeners();
      // An update that stopped stays up, so you see why.
      if (_following && (followingStatus.value?.startsWith('Update stopped') ?? false)) return;
      _hide = Timer(LoadStatus.linger, () => _show(false));
      unawaited(ArchiveLag.check());
    }
  }

  Future<void> _counts() async {
    final n = await Db.countNewer(source, _top);
    final c = await Db.count(source);
    final nw = await Db.newest(source);
    if (_disposed) return;
    _newer = n;
    _older = (c - _count0 - n).clamp(0, 1 << 30);
    _newest = nw;
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    PageLoad.loading.removeListener(_check);
    FollowingRefresher.active.removeListener(_check);
    followingStatus.removeListener(_changed);
    _tick?.cancel();
    _hide?.cancel();
    _anim.dispose();
    super.dispose();
  }
}

/// The bar itself, full width. Tap it for the full line.
class LoadStatusLine extends StatelessWidget {
  final LoadStatus status;
  const LoadStatusLine(this.status, {super.key});
  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final full = status.text;
    return Material(
      color: cs.surfaceContainerHigh.withValues(alpha: 0.94),
      child: InkWell(
        onTap: () => ScaffoldMessenger.maybeOf(context)
          ?..hideCurrentSnackBar()
          ..showSnackBar(SnackBar(content: Text(full))),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Align(
            alignment: Alignment.centerLeft,
            child: Text(compactStatus(full),
                key: const Key('load-status'),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(color: cs.onSurface, fontSize: 12.5)),
          ),
        ),
      ),
    );
  }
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

