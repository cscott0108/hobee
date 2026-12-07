import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hobee/app_lock.dart';
import 'package:hobee/shared_link.dart';
import 'package:hobee/space.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  tearDown(() {
    SharedLinks.debugReset();
    AppLock.debugReset();
  });

  group('reading links', () {
    test('posts, profiles and subreddits from the usual Reddit link shapes', () {
      expect(parseRedditLink('https://www.reddit.com/r/pics/comments/1abc23/a_title/'), const RedditLink(post: '1abc23', sub: 'pics'));
      expect(parseRedditLink('https://old.reddit.com/user/some_one/comments/xyz987/t/'), const RedditLink(post: 'xyz987', user: 'some_one'));
      expect(parseRedditLink('https://redd.it/1abc23'), const RedditLink(post: '1abc23'));
      expect(parseRedditLink('https://www.reddit.com/gallery/1abc23'), const RedditLink(post: '1abc23'));
      expect(parseRedditLink('https://reddit.com/comments/1abc23'), const RedditLink(post: '1abc23'));
      expect(parseRedditLink('https://www.reddit.com/u/some_one/'), const RedditLink(user: 'some_one'));
      expect(parseRedditLink('https://www.reddit.com/user/some-one/submitted/'), const RedditLink(user: 'some-one'));
      expect(parseRedditLink('https://m.reddit.com/r/EarthPorn/top?t=week'), const RedditLink(sub: 'EarthPorn'));
      expect(parseRedditLink('https://www.reddit.com/r/u_some_one/'), const RedditLink(user: 'some_one'));
    });

    test('a share message with words around the link, a link without https, and bare names', () {
      expect(parseRedditLink('Look at this! https://www.reddit.com/r/pics/comments/1abc23/x/?share_id=Q&utm_source=share'),
          const RedditLink(post: '1abc23', sub: 'pics'));
      expect(parseRedditLink('reddit.com/r/pics'), const RedditLink(sub: 'pics'));
      expect(parseRedditLink('u/some_one'), const RedditLink(user: 'some_one'));
      expect(parseRedditLink('/r/pics/'), const RedditLink(sub: 'pics'));
    });

    test('short share links are kept to be followed, with the subreddit as the fallback', () {
      expect(parseRedditLink('https://www.reddit.com/r/pics/s/AbCd123XyZ'),
          RedditLink(short: Uri.parse('https://www.reddit.com/r/pics/s/AbCd123XyZ'), sub: 'pics'));
    });

    test('not Reddit, Reddit media files and junk are not links', () {
      expect(parseRedditLink('https://example.com/r/pics'), isNull);
      expect(parseRedditLink('https://notreddit.com/r/pics'), isNull);
      expect(parseRedditLink('https://i.redd.it/abcdef123.jpg'), isNull);
      expect(parseRedditLink('https://v.redd.it/abcdef123'), isNull);
      expect(parseRedditLink('https://www.reddit.com/'), isNull);
      expect(parseRedditLink('https://www.reddit.com/r/a'), isNull); // too short a name
      expect(parseRedditLink('hello there'), isNull);
    });
  });

  group('short links', () {
    test('a short link is followed to the post it stands for', () async {
      SharedLinks.client = () => MockClient((r) async =>
          http.Response('', 301, headers: {'location': 'https://www.reddit.com/r/pics/comments/1abc23/a_title/?share_id=x'}));
      expect(await SharedLinks.resolveShort(Uri.parse('https://www.reddit.com/r/pics/s/AbCd123XyZ')), const RedditLink(post: '1abc23', sub: 'pics'));
    });

    test('a short link that leads nowhere gives null', () async {
      SharedLinks.client = () => MockClient((r) async => http.Response('nope', 404));
      expect(await SharedLinks.resolveShort(Uri.parse('https://www.reddit.com/r/pics/s/AbCd123XyZ')), isNull);
    });
  });

  group('behind the lock', () {
    final opened = <RedditLink>[];
    setUp(() {
      opened.clear();
      SharedLinks.open = (l) async => opened.add(l);
    });

    test('opens at once when nothing is locked', () {
      SharedLinks.handle('https://www.reddit.com/u/some_one');
      expect(opened, [const RedditLink(user: 'some_one')]);
    });

    test('waits for the unlock, then opens', () {
      AppLock.locked.value = true;
      SharedLinks.handle('https://www.reddit.com/u/some_one');
      expect(opened, isEmpty);
      AppLock.locked.value = false;
      expect(opened, [const RedditLink(user: 'some_one')]);
      AppLock.locked.value = true;
      AppLock.locked.value = false;
      expect(opened, hasLength(1)); // only once
    });

    test('the panic profile opens shared links too', () {
      Space.open(1);
      addTearDown(Space.debugReset);
      SharedLinks.handle('https://www.reddit.com/u/some_one');
      expect(opened, [const RedditLink(user: 'some_one')]);
    });

    test('check takes the shared text once', () async {
      var text = 'https://redd.it/1abc23';
      SharedLinks.take = () async {
        final t = text;
        text = '';
        return t;
      };
      await SharedLinks.check();
      await SharedLinks.check();
      expect(opened, [const RedditLink(post: '1abc23')]);
    });
  });

  testWidgets('Open link opens what was typed', (tester) async {
    final opened = <RedditLink>[];
    SharedLinks.open = (l) async => opened.add(l);
    await tester.pumpWidget(MaterialApp(
      home: Builder(builder: (c) => TextButton(onPressed: () => showOpenLinkDialog(c), child: const Text('go'))),
    ));
    await tester.tap(find.text('go'));
    await tester.pumpAndSettle();
    expect(tester.widget<FilledButton>(find.byKey(const Key('open-link-go'))).onPressed, isNull);
    await tester.enterText(find.byKey(const Key('open-link-field')), 'example.com');
    await tester.pump();
    expect(find.text('Not a Reddit link'), findsOneWidget);
    await tester.enterText(find.byKey(const Key('open-link-field')), 'r/pics');
    await tester.pump();
    await tester.tap(find.byKey(const Key('open-link-go')));
    await tester.pumpAndSettle();
    expect(opened, [const RedditLink(sub: 'pics')]);
  });
}
