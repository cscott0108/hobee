import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'app_lock.dart';
import 'archive.dart';
import 'find_ui.dart' show openPost;
import 'models.dart';
import 'nav.dart';
import 'space.dart';
import 'sub_search.dart' show validSub;
import 'sub_users.dart';

/// Where a Reddit link points. [post] (or [short], a reddit.com/r/x/s/CODE share link still to be followed) is
/// what to open; [user] or [sub] is the profile or subreddit the link names, opened when there's no post or the
/// post can't be found.
@immutable
class RedditLink {
  final String? post, user, sub;
  final Uri? short;
  const RedditLink({this.post, this.user, this.sub, this.short});

  @override
  bool operator ==(Object other) => other is RedditLink && other.post == post && other.user == user && other.sub == sub && other.short == short;
  @override
  int get hashCode => Object.hash(post, user, sub, short);
  @override
  String toString() => 'RedditLink(post: $post, user: $user, sub: $sub, short: $short)';
}

final _postId = RegExp(r'^[a-z0-9]{4,10}$');
final _url = RegExp(r'''(?<![A-Za-z0-9.-])(?:https?://)?(?:[A-Za-z0-9-]+\.)*(?:reddit\.com|redd\.it)(?:/[^\s<>"']*)?''', caseSensitive: false);
final _bare = RegExp(r'^/?(u|user|r)/([A-Za-z0-9_-]{2,30})/?$', caseSensitive: false);

/// The Reddit link in [text] (a shared message, a pasted URL, or a bare u/name or r/name), null when there's none.
RedditLink? parseRedditLink(String text) {
  final t = text.trim();
  final b = _bare.firstMatch(t);
  if (b != null) return _named(b.group(1)!.toLowerCase(), b.group(2)!);
  final m = _url.firstMatch(t);
  if (m == null) return null;
  var s = m.group(0)!;
  if (!s.toLowerCase().startsWith('http')) s = 'https://$s';
  final u = Uri.tryParse(s);
  if (u == null) return null;
  final host = u.host.toLowerCase();
  final seg = [for (final x in u.pathSegments) if (x.isNotEmpty) x];
  // redd.it/ID is a post; i.redd.it, v.redd.it and preview.redd.it are media files, not posts.
  if (host == 'redd.it') return seg.isEmpty ? null : _post(seg[0], null);
  if ((host != 'reddit.com' && !host.endsWith('.reddit.com')) || seg.isEmpty) return null;
  final head = seg[0].toLowerCase();
  if ((head == 'comments' || head == 'gallery') && seg.length > 1) return _post(seg[1], null);
  if ((head == 'r' || head == 'u' || head == 'user') && seg.length > 1) {
    final where = _named(head, seg[1]);
    if (where == null) return null;
    final kind = seg.length > 3 ? seg[2].toLowerCase() : '';
    if (kind == 'comments') return _post(seg[3], where);
    if (kind == 's') return RedditLink(short: Uri.https('www.reddit.com', '/${seg.take(4).join('/')}'), user: where.user, sub: where.sub);
    return where;
  }
  return null;
}

RedditLink? _named(String head, String name) {
  if (head == 'r') {
    // A user's own profile space (r/u_name) is that user.
    if (name.toLowerCase().startsWith('u_')) return _named('u', name.substring(2));
    return validSub.hasMatch(name) ? RedditLink(sub: name) : null;
  }
  return validName.hasMatch(name) ? RedditLink(user: name) : null;
}

RedditLink? _post(String id, RedditLink? where) {
  final i = id.toLowerCase();
  return _postId.hasMatch(i) ? RedditLink(post: i, user: where?.user, sub: where?.sub) : null;
}

/// Links shared to Hobees (Reddit's Share → Hobees) and pasted into Open link.
///
/// A shared link waits behind the lock: it opens only once the app lock (or the start-up PIN) is passed. The
/// panic profile never opens one, so whoever watched the panic PIN go in can't see what was shared; a switch
/// between profiles restarts the app, which drops it as well.
class SharedLinks {
  static const _ch = MethodChannel('hobee/share');

  /// The text shared since the last call, once (replaceable in tests).
  static Future<String?> Function() take = _take;
  /// Opens a link (replaceable in tests).
  static Future<void> Function(RedditLink l) open = _open;
  /// The open profile (replaceable in tests).
  static int Function() profile = () => Space.id;
  static http.Client Function() client = http.Client.new;

  static RedditLink? _pending;

  static Future<String?> _take() async {
    try {
      return await _ch.invokeMethod<String>('take');
    } catch (_) {
      return null;
    }
  }

  /// At start and on every resume, after the app lock has locked (or not).
  static Future<void> check() async {
    final t = await take();
    if (t != null && t.trim().isNotEmpty) handle(t);
  }

  static void handle(String text) {
    if (profile() != 0) return;
    final l = parseRedditLink(text);
    if (l == null) {
      _say('Hobees can only open Reddit links');
      return;
    }
    _pending = l;
    _whenUnlocked();
  }

  static void _whenUnlocked() {
    AppLock.locked.removeListener(_whenUnlocked);
    if (AppLock.locked.value) {
      AppLock.locked.addListener(_whenUnlocked);
      return;
    }
    final l = _pending;
    _pending = null;
    if (l != null) open(l);
  }

  /// Follows a reddit.com/…/s/CODE share link to the post it stands for. Null when it leads nowhere.
  static Future<RedditLink?> resolveShort(Uri u) async {
    final c = client();
    try {
      var at = u;
      for (var hop = 0; hop < 3; hop++) {
        final rq = http.Request('GET', at)
          ..followRedirects = false
          ..headers['User-Agent'] = 'android:io.github.cscott0108.hobees:v$appVersion (gallery app)';
        final s = await c.send(rq).timeout(const Duration(seconds: 10));
        unawaited(s.stream.listen(null, cancelOnError: true).cancel().catchError((_) {}));
        final loc = s.headers['location'];
        if (s.statusCode < 300 || s.statusCode >= 400 || loc == null) return null;
        at = at.resolve(loc);
        final l = parseRedditLink('$at');
        if (l == null || l.short == null) return l;
      }
    } catch (_) {
    } finally {
      c.close();
    }
    return null;
  }

  static Future<void> _open(RedditLink l) async {
    var link = l;
    if (l.short != null) {
      // Short link that doesn't lead to a post: the subreddit or profile it was shared from.
      link = await resolveShort(l.short!) ?? RedditLink(user: l.user, sub: l.sub);
    }
    if (link.post != null) {
      Post? p;
      try {
        p = await Archive.postById(link.post!);
      } catch (_) {}
      final ctx = navKey.currentContext;
      if (ctx == null || !ctx.mounted) return;
      if (p != null && p.media.isNotEmpty) {
        navKey.currentState?.popUntil((r) => r.isFirst);
        openPost(ctx, p);
        return;
      }
      if (p != null && canOpenAuthor(p.author)) {
        _say('That post has no pictures or videos, so here is its author');
        openAuthor(ctx, p.author);
        return;
      }
      _say(p == null ? 'That post isn\'t in the archive yet' : 'That post has no pictures or videos');
    }
    final ctx = navKey.currentContext;
    if (ctx == null || !ctx.mounted) return;
    if (link.user != null) {
      openAuthor(ctx, link.user!);
    } else if (link.sub != null) {
      openSubreddit(ctx, link.sub!);
    } else if (link.post == null) {
      _say('Couldn\'t open that link');
    }
  }

  static void _say(String s) {
    final m = messengerKey.currentState;
    m?.hideCurrentSnackBar();
    m?.showSnackBar(SnackBar(content: Text(s)));
  }

  @visibleForTesting
  static void debugReset() {
    AppLock.locked.removeListener(_whenUnlocked);
    _pending = null;
    take = _take;
    open = _open;
    profile = () => Space.id;
    client = http.Client.new;
  }
}

/// Open link: paste a Reddit link (or type u/name or r/name) and open it.
Future<void> showOpenLinkDialog(BuildContext context) async {
  final l = await showDialog<RedditLink>(context: context, builder: (_) => const _OpenLinkDialog());
  if (l != null) await SharedLinks.open(l);
}

class _OpenLinkDialog extends StatefulWidget {
  const _OpenLinkDialog();
  @override
  State<_OpenLinkDialog> createState() => _OpenLinkDialogState();
}

class _OpenLinkDialogState extends State<_OpenLinkDialog> {
  final c = TextEditingController();

  @override
  void dispose() {
    c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final link = parseRedditLink(c.text);
    void go() {
      if (link != null) Navigator.pop(context, link);
    }
    return AlertDialog(
      title: const Text('Open a Reddit link'),
      content: TextField(
        key: const Key('open-link-field'),
        controller: c,
        autofocus: true,
        keyboardType: TextInputType.url,
        onChanged: (_) => setState(() {}),
        onSubmitted: (_) => go(),
        decoration: InputDecoration(
          hintText: 'Link, u/name or r/name',
          border: const OutlineInputBorder(),
          errorText: c.text.trim().isNotEmpty && link == null ? 'Not a Reddit link' : null,
          // The clipboard is read only on this tap, never by itself.
          suffixIcon: IconButton(
            key: const Key('open-link-paste'),
            tooltip: 'Paste',
            icon: const Icon(Icons.content_paste),
            onPressed: () async {
              final t = (await Clipboard.getData(Clipboard.kTextPlain))?.text;
              if (t != null && mounted) setState(() => c.text = t.trim());
            },
          ),
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
        FilledButton(key: const Key('open-link-go'), onPressed: link == null ? null : go, child: const Text('Open')),
      ],
    );
  }
}
