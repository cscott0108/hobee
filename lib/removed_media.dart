import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:sqflite/sqflite.dart' show ConflictAlgorithm;
import 'archive.dart' show isRemoved, MediaCheck;
import 'db.dart';
import 'models.dart';

/// Posts whose media is gone: Reddit marks them removed (author or text [deleted] / [removed]) and the host
/// refused or deleted their media (401/403/404/410), or the host deleted it (404/410 everywhere) whatever Reddit
/// says. The post itself still exists, so it moves to the text posts with a "media removed" note instead of a
/// broken tile. A live post's 403 alone doesn't count: that may just be a blocked host.
class RemovedMedia {
  static final _ids = <String>{};

  /// Found automatically while you're scrolled down the grid: saved, but the tiles leave once you're back at
  /// the top ([release]), so the grid doesn't shift under you. Your own moves apply at once.
  static final _held = <String>{};
  static bool Function() holdAuto = () => false;

  /// Bumps (at most a few times a second) when posts move to text, so the grid refilters.
  static final version = ValueNotifier<int>(0);
  static Timer? _bump;

  static bool has(String id) => _ids.contains(id) || _held.contains(id);

  /// Back at the top: the held posts move to text now.
  static void release() {
    if (_held.isEmpty) return;
    _ids.addAll(_held);
    _held.clear();
    _changed();
  }

  static Future<void> load() async {
    final rows = await (await Db.db).query('media_gone', columns: ['id']);
    _ids
      ..clear()
      ..addAll([for (final r in rows) r['id'] as String]);
  }

  /// [p]'s media failed with a refused / deleted answer everywhere. Moves it to text if Reddit marks it removed.
  static void refused(Post p) {
    if (isRemoved(p)) _add(p.id, auto: true);
  }

  /// Every link of [p]'s picture answered deleted (404/410): it counts as gone ('Hide gone images') and the post
  /// moves to text, also when Reddit doesn't mark it removed (spam posts' pictures are deleted within hours).
  static void deleted(Post p) {
    MediaCheck.markGone(p.id);
    _add(p.id, auto: true);
  }

  /// You said [p]'s media is gone (long press or the viewer's menu): moves to text whatever Reddit says.
  static void manual(Post p) => _add(p.id);

  /// Back to the grid (undo, or 'Restore media' on a text post).
  static void restore(String id) {
    final held = _held.remove(id);
    if (!_ids.remove(id) && !held) return;
    unawaited(Db.db.then((d) => d.delete('media_gone', where: 'id=?', whereArgs: [id])).catchError((_) => 0));
    _changed();
  }

  static void _add(String id, {bool auto = false}) {
    if (_ids.contains(id)) return;
    final hold = auto && holdAuto();
    if (hold && !_held.add(id)) return;
    if (!hold) _held.remove(id);
    unawaited(Db.db.then((d) => d.insert('media_gone', {'id': id, 'at': DateTime.now().millisecondsSinceEpoch},
        conflictAlgorithm: ConflictAlgorithm.replace)).catchError((_) => 0));
    if (hold) return;
    _ids.add(id);
    _changed();
  }

  static void _changed() {
    _bump ??= Timer(const Duration(milliseconds: 400), () {
      _bump = null;
      version.value++;
    });
  }

  /// Every link of [p]'s media answered [code] (403 refused, 404/410 deleted): a removed post moves to text,
  /// any other post only when deleted, since a 403 can be a blocked host.
  static void dead(Post p, int code) {
    if (isRemoved(p)) {
      refused(p);
    } else if (code == 404 || code == 410) {
      deleted(p);
    }
  }

  /// [p] as the lists show it: without media when that's gone.
  static Post shown(Post p) =>
      p.media.isEmpty || !_ids.contains(p.id) ? p : Post(p.id, p.title, p.subreddit, p.author, p.permalink, p.created, const [], p.raw);

  @visibleForTesting
  static void debugReset() {
    _ids.clear();
    _held.clear();
    holdAuto = () => false;
    _bump?.cancel();
    _bump = null;
  }
}
