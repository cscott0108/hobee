import 'package:flutter/material.dart';
import 'follows_ui.dart';
import 'nav.dart';

/// Where the followed list was when you opened a user or subreddit from it: which list, how it was sorted and
/// filtered, how far down, and the page under it.
class ListSpot {
  final int? profile;
  final double offset;
  final String sortBy;
  final Object? only;
  final int tab;
  final String? under, prevBefore, returnBefore;
  String? opened;
  ListSpot(this.profile, this.offset, this.sortBy, this.only, this.tab, this.under, this.prevBefore, this.returnBefore);
}

/// Back from a user or subreddit opened from the followed list goes back to that list, where you left it.
class ListBack {
  static ListSpot? spot;

  /// Reopens the list (test seam; the app pushes it on the root navigator).
  static void Function(ListSpot s) reopen = (s) => navKey.currentState?.push(MaterialPageRoute(
      builder: (_) => FollowsScreen(profile: s.profile, initialOffset: s.offset, initialSort: s.sortBy, initialOnly: s.only)));

  /// Call right before the list opens a page.
  static void leaving(int? profile, double offset, String sortBy, Object? only) =>
      spot = ListSpot(profile, offset, sortBy, only, mainTab.value, deepSource.value, deepPrev.value, deepReturn.value);

  /// Call once the page is open.
  static void opened() {
    final s = spot;
    if (s == null) return;
    s.opened = deepSource.value;
    if (s.opened == null || s.opened == s.under) spot = null; // nothing new opened
  }

  /// Back from the page the list opened: restores the page under the list and reopens it. True when handled.
  static bool back() {
    final s = spot;
    if (s == null || s.opened != deepSource.value || mainTab.value != 1) return false;
    spot = null;
    deepSource.value = s.under;
    deepReturn.value = s.returnBefore;
    deepPrev.value = s.prevBefore;
    mainTab.value = s.tab;
    WidgetsBinding.instance.addPostFrameCallback((_) => reopen(s));
    WidgetsBinding.instance.ensureVisualUpdate();
    return true;
  }

  @visibleForTesting
  static void reset() => spot = null;
}
