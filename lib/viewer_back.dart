import 'package:flutter/material.dart';
import 'nav.dart';
import 'viewer.dart';

/// Where you were when you opened a user or subreddit from the viewer: the page under it and the picture.
class ViewerSpot {
  final List<Entry> entries;
  final int index;
  final int tab;
  final String? under, prevBefore, returnBefore;
  String? opened;
  ViewerSpot(this.entries, this.index, this.tab, this.under, this.prevBefore, this.returnBefore);
}

/// Back from a user or subreddit opened in the viewer goes back to that picture, then to the page under it.
/// Stacks: Following → picture → subreddit → picture → user goes back the same way. Keeps posts, not pictures.
class ViewerBack {
  static const max = 10;
  static final stack = <ViewerSpot>[];

  /// The open viewer's entries and picture (set by it; null when none, or one showing saved files).
  static ({List<Entry> entries, int index}) Function()? current;
  static Object? _owner;
  static void register(Object owner, ({List<Entry> entries, int index}) Function() at) {
    _owner = owner;
    current = at;
  }

  static void unregister(Object owner) {
    if (_owner != owner) return;
    _owner = null;
    current = null;
  }

  /// Opens the viewer again (test seam; the app pushes it on the root navigator).
  static void Function(List<Entry> entries, int index) reopen = (entries, index) =>
      navKey.currentState?.push(MaterialPageRoute(builder: (_) => Viewer(entries: entries, start: index)));

  /// Call right before a page is opened from wherever you are: remembers the viewer, if one is open.
  static ViewerSpot? leaving() {
    final at = current?.call();
    if (at == null) return null;
    final s = ViewerSpot(at.entries, at.index, mainTab.value, deepSource.value, deepPrev.value, deepReturn.value);
    stack.add(s);
    if (stack.length > max) stack.removeAt(0);
    return s;
  }

  /// Call once the page is open, with what [leaving] returned.
  static void opened(ViewerSpot? s) {
    if (s == null) return;
    s.opened = deepSource.value;
    if (s.opened == null || s.opened == s.under) stack.remove(s); // nothing new opened: nothing to go back from
  }

  /// Back from the page a viewer opened: restores the page under it and reopens the picture. True when handled.
  /// [backToSub] keeps subreddit results alive (same scroll, filters put back) when that's where it was.
  static bool back({required bool Function() backToSub}) {
    if (stack.isEmpty || stack.last.opened != deepSource.value || mainTab.value != 1) return false;
    final s = stack.removeLast();
    if (s.under != null && deepReturn.value == s.under) {
      backToSub();
    } else {
      deepSource.value = s.under;
      deepReturn.value = s.returnBefore;
    }
    deepPrev.value = s.prevBefore;
    mainTab.value = s.tab;
    final i = s.index.clamp(0, s.entries.length - 1);
    if (s.entries.isEmpty) return true;
    WidgetsBinding.instance.addPostFrameCallback((_) => reopen(s.entries, i));
    WidgetsBinding.instance.ensureVisualUpdate(); // that frame comes even if nothing else changed
    return true;
  }

  @visibleForTesting
  static void reset() {
    stack.clear();
    current = null;
    _owner = null;
  }
}
