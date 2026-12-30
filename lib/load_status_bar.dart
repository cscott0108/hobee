import 'public_sources.dart' show Redlib;
import 'dart:async';
import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart' show Ticker, TickerCallback, TickerProvider;
import 'age.dart';
import 'app_active.dart' show AppActive, PageLoad;
import 'archive_lag.dart';
import 'db.dart';
import 'following.dart';
import 'page_check.dart';

/// A page's loading progress for the drop-down bar between its title row and its search bar: what it's doing,
/// and how many posts this update found newer than the top of the page (they go to the top; the "new posts" pill
/// counts them) and older (they slot in further down). [extent] grows from 0 to [height] when loading starts and
/// shrinks back a few seconds after it ends; the page's top bar grows with it, so nothing is covered.
class LoadStatus extends ChangeNotifier implements TickerProvider {
  final String source;

  /// Height of the open bar with one line of text; a longer line wraps and the bar grows (see [full]).
  static const double height = 30;

  /// The bar's text size, and the most lines it wraps to.
  static const double textSize = 12.5;
  static const int maxLines = 3;

  /// How long "Done · …" stays up. Test seam.
  @visibleForTesting
  static Duration linger = const Duration(seconds: 5);

  /// How often the counts are read again while loading. Test seam.
  @visibleForTesting
  static Duration every = const Duration(seconds: 2);

  /// How often the times in an open bar ("last success 5m ago") are brought up to date. Test seam.
  @visibleForTesting
  static Duration ageEvery = const Duration(seconds: 30);
  @visibleForTesting
  static DateTime Function() clock = DateTime.now;

  late final AnimationController _anim =
      AnimationController(vsync: this, duration: const Duration(milliseconds: 220))..addListener(notifyListeners);
  bool _busy = false, _shown = false, _disposed = false;
  int _top = 0, _count0 = 0, _newer = 0, _older = 0, _newest = 0;
  Timer? _tick, _hide, _age;
  CheckRecord _rec = const CheckRecord();
  String? _note;

  LoadStatus(this.source) {
    PageLoad.loading.addListener(_check);
    FollowingRefresher.active.addListener(_check);
    followingStatus.addListener(_changed);
    PageCheck.version.addListener(_reread);
    _check();
    _reread();
  }

  /// The page's last success and failure, read again whenever a check is recorded. A check that just failed
  /// keeps the bar up, so you see it.
  Future<void> _reread() async {
    final r = await PageCheck.read(source);
    if (_disposed) return;
    _rec = r;
    if (!_busy && _shown && r.failedLast) _hide?.cancel();
    notifyListeners();
  }

  /// Shows [note] for a moment instead of loading (e.g. a page your Following list has just checked).
  void showNote(String note) {
    if (_disposed || _busy) return;
    _note = note;
    _hide?.cancel();
    _show(true);
    notifyListeners();
    _hide = Timer(LoadStatus.linger, () => _show(false));
  }

  @override
  Ticker createTicker(TickerCallback onTick) => Ticker(onTick, debugLabel: 'load-status');

  double _width = 0;
  TextStyle _style = const TextStyle();
  TextScaler _scaler = TextScaler.noScaling;

  /// Called by the page as it builds: the screen width and text style, so [full] knows how many lines the text
  /// wraps to.
  void fit(BuildContext context) {
    _width = MediaQuery.sizeOf(context).width;
    _style = Theme.of(context).textTheme.bodyMedium ?? const TextStyle(); // the bar's Material sets this
    _scaler = MediaQuery.textScalerOf(context).clamp(maxScaleFactor: 1.15);
  }

  /// Height of the open bar for the current text: [height] for one line, taller when it wraps.
  double get full {
    if (_width <= 32) return height;
    final tp = TextPainter(
      text: TextSpan(text: compactStatus(text), style: _style.copyWith(fontSize: textSize)),
      textDirection: TextDirection.ltr,
      textScaler: _scaler,
      maxLines: maxLines,
    )..layout(maxWidth: _width - 32);
    final h = tp.height;
    tp.dispose();
    return math.max(height, (h + 14).ceilToDouble());
  }

  /// How much of the bar shows now (0 to [full]).
  double get extent => Curves.easeOut.transform(_anim.value) * full;
  bool get shown => _shown;

  /// The full line; the bar shows [compactStatus] of it.
  String get text => !_busy && _note != null
      ? _note!
      : loadStatusLine(
          following: _following, busy: _busy, followingLine: followingStatus.value, newer: _newer, older: _older, newest: _newest,
          check: _rec, now: clock());

  bool get _following => isFollowing(source);
  bool get _nowBusy =>
      _following ? FollowingRefresher.active.value == source : PageLoad.loading.value.containsKey(source);

  void _show(bool on) {
    if (_disposed || _shown == on) return;
    _shown = on;
    // The bar can stay up for a long time (an update that stopped, the archive switched off): its times move on.
    _age?.cancel();
    _age = on ? Timer.periodic(ageEvery, (_) => notifyListeners()) : null;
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
      _note = null;
      _hide?.cancel();
      _top = await Db.newest(source);
      _count0 = await Db.count(source);
      if (_disposed) return;
      _newer = _older = 0;
      _show(true);
      notifyListeners();
      _tick?.cancel();
      _tick = Timer.periodic(LoadStatus.every, (_) {
        if (AppActive.on.value) _counts(); // off screen nobody reads them, and counting a big list isn't free
      });
    } else if (!b && _busy) {
      _busy = false;
      _tick?.cancel();
      await _counts();
      _rec = await PageCheck.read(source);
      if (_disposed) return;
      notifyListeners();
      // An update that stopped or failed stays up, so you see why.
      if (_following && stoppedLine(followingStatus.value)) return;
      if (_rec.failedLast) return;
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
    PageCheck.version.removeListener(_reread);
    _tick?.cancel();
    _hide?.cancel();
    _age?.cancel();
    _anim.dispose();
    super.dispose();
  }
}

/// The bar itself, full width; a long line wraps. Tap it to see the line in a snack bar too.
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
                maxLines: LoadStatus.maxLines,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(color: cs.onSurface, fontSize: LoadStatus.textSize)),
          ),
        ),
      ),
    );
  }
}

/// Whether the Following line says why an update stopped (a failed batch, or your SecuRDP link down or refusing
/// the key during a mirror pass) or slowed down (a rate limit turned Fast catch-up off): the bar keeps it up
/// instead of "Done", so you see why.
bool stoppedLine(String? line) =>
    line != null &&
    (line.startsWith('Update stopped') ||
        line.contains('Secure path not connected') ||
        line.contains('SecuRDP refused the key') ||
        line.contains('Fast catch-up turned off') ||
        line.contains('Arctic Shift is down') ||
        line.contains('Arctic Shift is off'));

/// The bar's text. [newest]: the newest post's created_utc (seconds), for "newest 2h ago" once done.
@visibleForTesting
String loadStatusLine({
  required bool following,
  required bool busy,
  String? followingLine,
  required int newer,
  required int older,
  int newest = 0,
  CheckRecord? check,
  DateTime? now,
}) {
  final counts = '+$newer newer · +$older older';
  if (busy) return '${following ? (followingLine ?? 'Updating…') : 'Loading posts…'} · $counts';
  final ct = check == null ? '' : checkText(check, now: now);
  final tail = ct.isEmpty ? '' : ' · $ct';
  // Your Redlib's link was down at the last check: say that and what to do, not just "Check failed". On Following the
  // line of a later round, which didn't ask Redlib again, would hide it.
  final why = check != null && check.failedLast ? (check.why ?? '').toLowerCase() : '';
  if (why.contains(Redlib.notConnected) && !(following && (followingLine ?? '').contains('Secure path not connected'))) {
    return 'Secure path not connected · open SecuRDP · $counts$tail';
  }
  if (following && stoppedLine(followingLine)) return '$followingLine · $counts$tail';
  if (check != null && check.failedLast) return 'Check failed · $counts$tail';
  final age = newer > 0 && newest > 0 ? shortAge(newest, now: now) : '';
  return 'Done · $counts${age.isEmpty ? '' : ' · newest ${age == 'now' ? 'just now' : '$age ago'}'}$tail';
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

