import 'package:flutter/material.dart';
import 'app_active.dart' show PageLoad;
import 'following.dart' show FollowingRefresher;
import 'feed.dart';
import 'filters.dart';
import 'gallery.dart';
import 'keyword_ui.dart';
import 'load_status_bar.dart';

/// Gallery grid or feed (Card/Slides/Compact), following the chosen post layout.
class PostsView extends StatelessWidget {
  final String? title;
  final bool sources;
  final Widget? leading;
  final List<Widget> actions;
  final Widget? header;
  final VoidCallback? onTitleTap;
  /// The source whose loading shows in the drop-down bar under the top bar (null: no bar).
  final String? statusSource;
  const PostsView(
      {super.key, this.title, this.sources = true, this.leading, this.actions = const [], this.header, this.onTitleTap, this.statusSource});
  @override
  Widget build(BuildContext context) {
    final header = Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [?this.header, const KeywordChips()]);
    final view = ValueListenableBuilder(
        valueListenable: postLayout,
        builder: (_, l, _) => l == PostLayout.gallery
            ? GalleryScreen(key: const ValueKey('g'), title: title, sources: sources, leading: leading, actions: actions, header: header, onTitleTap: onTitleTap)
            : FeedScreen(key: const ValueKey('f'), title: title, sources: sources, leading: leading, actions: actions, header: header, onTitleTap: onTitleTap),
      );
    final src = statusSource;
    if (src == null) return view;
    // Just under the top bar (title row plus the search and filter rows), clipped so it slides out from under it.
    final top = MediaQuery.paddingOf(context).top + kToolbarHeight + SourceAndFilterBar(sources: sources).preferredSize.height;
    return Stack(children: [
      view,
      Positioned(top: top, left: 0, right: 0, child: ClipRect(child: LoadStatusBar(src, key: ValueKey('bar-$src')))),
    ]);
  }
}

/// Small spinning ring for a page's top bar while it loads.
class LoadRing extends StatelessWidget {
  const LoadRing({super.key});
  @override
  Widget build(BuildContext context) => const Padding(
        padding: EdgeInsets.symmetric(horizontal: 8),
        child: Center(widthFactor: 1, child: SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2.2))),
      );
}

/// The ring for a user or subreddit page while that page is loading posts (opening it, pulling to refresh,
/// older posts as you scroll). Background Following checks don't show here.
class PageLoadRing extends StatelessWidget {
  final String source;
  const PageLoadRing(this.source, {super.key});
  @override
  Widget build(BuildContext context) => ValueListenableBuilder(
        valueListenable: PageLoad.loading,
        builder: (_, m, _) => m.containsKey(source) ? const LoadRing(key: Key('page-loading')) : const SizedBox.shrink(),
      );
}

/// The ring for a Following page while its refresh round runs.
class FollowingLoadRing extends StatelessWidget {
  final String source;
  const FollowingLoadRing(this.source, {super.key});
  @override
  Widget build(BuildContext context) => ValueListenableBuilder(
        valueListenable: FollowingRefresher.active,
        builder: (_, s, _) => s == source ? const LoadRing(key: Key('following-loading')) : const SizedBox.shrink(),
      );
}
