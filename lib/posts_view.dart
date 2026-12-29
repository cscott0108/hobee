import 'package:flutter/material.dart';
import 'app_active.dart' show PageLoad;
import 'following.dart' show FollowingRefresher;
import 'feed.dart';
import 'filters.dart';
import 'gallery.dart';
import 'keyword_ui.dart';

/// Gallery grid or feed (Card/Slides/Compact), following the chosen post layout.
class PostsView extends StatelessWidget {
  final String? title;
  final bool sources;
  final Widget? leading;
  final List<Widget> actions;
  final Widget? header;
  final VoidCallback? onTitleTap;
  /// The source whose loading shows in a bar that drops down above the search row (null: no bar).
  final String? statusSource;
  const PostsView(
      {super.key, this.title, this.sources = true, this.leading, this.actions = const [], this.header, this.onTitleTap, this.statusSource});
  @override
  Widget build(BuildContext context) {
    final header = Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [?this.header, const KeywordChips()]);
    final view = ValueListenableBuilder(
        valueListenable: postLayout,
        builder: (_, l, _) => l == PostLayout.gallery
            ? GalleryScreen(key: const ValueKey('g'), title: title, sources: sources, leading: leading, actions: actions, header: header, onTitleTap: onTitleTap, statusSource: statusSource)
            : FeedScreen(key: const ValueKey('f'), title: title, sources: sources, leading: leading, actions: actions, header: header, onTitleTap: onTitleTap, statusSource: statusSource),
      );
    return view;
  }
}

/// Small ring for a page's top bar while it loads: spinning, or filled up to [value].
class LoadRing extends StatelessWidget {
  final double? value;
  const LoadRing({super.key, this.value});
  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8),
        child: Center(
          widthFactor: 1,
          child: SizedBox(
            width: 20,
            height: 20,
            child: CircularProgressIndicator(
              strokeWidth: 2.2,
              value: value,
              backgroundColor: value == null ? null : Theme.of(context).colorScheme.onSurface.withValues(alpha: 0.2),
            ),
          ),
        ),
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

/// The ring for a Following page while its refresh round runs. It fills up as pages are read: a round takes many
/// minutes, and a spinning ring redrew the whole screen 60 times a second for all of it (about 70% of a core).
class FollowingLoadRing extends StatelessWidget {
  final String source;
  const FollowingLoadRing(this.source, {super.key});
  @override
  Widget build(BuildContext context) => ValueListenableBuilder(
        valueListenable: FollowingRefresher.active,
        builder: (_, s, _) => s != source
            ? const SizedBox.shrink()
            : ValueListenableBuilder(
                valueListenable: FollowingRefresher.progress,
                builder: (_, v, _) => LoadRing(key: const Key('following-loading'), value: v.clamp(0.04, 1.0)),
              ),
      );
}
