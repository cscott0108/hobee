import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';

/// A gallery's tiles show together: each tile's picture waits, hidden, until every tile of its post that is on
/// screen has its picture (or has given up), then they fade in at once. Once the first picture is ready the rest
/// get [maxWait]; a slow or dead one then stops holding the others back. Tiles built later (scrolled to) show as
/// they load.
class GalleryReveal {
  static Duration maxWait = const Duration(seconds: 2);
  static final _groups = <String, RevealGroup>{};

  /// A tile of post [id] joins its group (call [TileReveal.leave] when the tile goes).
  static TileReveal join(String id) => TileReveal._(_groups.putIfAbsent(id, () => RevealGroup._(id)));

  /// Groups with tiles on screen (for tests).
  @visibleForTesting
  static int get open => _groups.length;
}

/// The tiles of one post on screen.
class RevealGroup {
  final String id;
  final shown = ValueNotifier<bool>(false);
  int _members = 0, _ready = 0;
  Timer? _timer;
  bool _checking = false;
  RevealGroup._(this.id);

  void _show() {
    _timer?.cancel();
    _timer = null;
    if (!shown.value) shown.value = true;
  }

  void _changed() {
    if (shown.value) return;
    if (_ready > 0) _timer ??= Timer(GalleryReveal.maxWait, _show);
    if (_checking) return;
    _checking = true;
    // Often called while a tile builds (a picture already in memory): look after this frame, not during it.
    SchedulerBinding.instance.addPostFrameCallback((_) {
      _checking = false;
      if (_members > 0 && _ready >= _members) _show();
    });
    SchedulerBinding.instance.ensureVisualUpdate();
  }
}

/// One tile's place in its post's [RevealGroup].
class TileReveal {
  final RevealGroup _g;
  bool _isReady = false, _left = false;
  TileReveal._(this._g) {
    _g._members++;
  }

  /// True once the post's tiles may show.
  ValueListenable<bool> get shown => _g.shown;

  /// This tile's picture is ready, or it has none that will load.
  void ready() {
    if (_isReady || _left) return;
    _isReady = true;
    _g._ready++;
    _g._changed();
  }

  /// The tile went (scrolled away, or now shows something else).
  void leave() {
    if (_left) return;
    _left = true;
    _g._members--;
    if (_isReady) _g._ready--;
    if (_g._members <= 0) {
      _g._timer?.cancel();
      if (identical(GalleryReveal._groups[_g.id], _g)) GalleryReveal._groups.remove(_g.id);
    } else {
      _g._changed();
    }
  }
}
