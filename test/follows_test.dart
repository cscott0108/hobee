import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hobee/db.dart';
import 'package:hobee/follows.dart';
import 'package:hobee/follows_ui.dart';
import 'package:hobee/list_back.dart';
import 'package:hobee/nav.dart';
import 'package:hobee/sub_search.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

List<String> labels(String text) => parseFollowList(text).follows.map((f) => f.label).toList();

void main() {
  group('parser', () {
    test('r/ and u/ forms, with and without leading slash, /user/', () {
      expect(labels('r/pics /r/aww u/spez /u/kn0thing /user/Some_One'), ['r/pics', 'r/aww', 'u/spez', 'u/kn0thing', 'u/Some_One']);
    });

    test('comma, semicolon, space and newline separated', () {
      expect(labels('r/a1,r/b2; r/c3\nr/d4\r\nr/e5'), ['r/a1', 'r/b2', 'r/c3', 'r/d4', 'r/e5']);
    });

    test('reddit and old.reddit URLs, trailing slash and query ignored', () {
      expect(
          labels('https://www.reddit.com/r/EarthPorn/ https://old.reddit.com/user/spez/submitted/?sort=new '
              'reddit.com/u/kn0thing np.reddit.com/r/pics?x=1#top'),
          ['r/EarthPorn', 'u/spez', 'u/kn0thing', 'r/pics']);
    });

    test('multireddit link with u_ entries and hyphenated usernames', () {
      final r = parseFollowList('https://old.reddit.com/r/pics+aww+u_some-user+EarthPorn+u_Other_Name+oddlysatisfying/');
      expect(r.follows.map((f) => f.label), ['r/pics', 'r/aww', 'u/some-user', 'r/EarthPorn', 'u/Other_Name', 'r/oddlysatisfying']);
      expect(r.subs, 4);
      expect(r.users, 2);
    });

    test('a 300+ name multireddit link', () {
      final names = [for (var i = 0; i < 260; i++) 'sub$i', for (var i = 0; i < 60; i++) 'u_user-$i'];
      final r = parseFollowList('https://old.reddit.com/r/${names.join('+')}/');
      expect(r.subs, 260);
      expect(r.users, 60);
      expect(r.skipped, isEmpty);
    });

    test('dedupes case-insensitively, keeping the first spelling', () {
      expect(labels('r/Pics r/pics /r/PICS u/Spez u/spez u_SPEZ'), ['r/Pics', 'u/Spez']);
    });

    test('bare names are subreddits; u_ bare names are users', () {
      expect(labels('pics aww u_spez'), ['r/pics', 'r/aww', 'u/spez']);
    });

    test('CSV with a subreddit column (Reddit data export)', () {
      const csv = 'id,subreddit\n2qh0u,pics\n2qh1o,"aww"\nabc,u_some-user\n';
      expect(labels(csv), ['r/pics', 'r/aww', 'u/some-user']);
    });

    test('junk is reported, not imported', () {
      final r = parseFollowList('r/ok_name https://www.reddit.com/r/pics/comments/abc/title/ r/x !!! r/way_too_long_subreddit_name_here');
      expect(r.follows.map((f) => f.label), ['r/ok_name', 'r/pics']);
      expect(r.skipped, containsAll(['x', 'way_too_long_subreddit_name_here']));
    });

    test('export as text and CSV', () {
      final fs = const [Follow(FollowKind.sub, 'pics'), Follow(FollowKind.user, 'spez')];
      expect(exportFollows(fs), 'r/pics\nu/spez');
      expect(exportFollows(fs, csv: true), 'kind,name\nsubreddit,pics\nuser,spez');
      expect(labels(exportFollows(fs)), ['r/pics', 'u/spez']); // round-trips
      expect(labels(exportFollows(fs, csv: true)), ['r/pics', 'u/spez']);
    });
  });

  group('store', () {
    setUpAll(() async {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
      SharedPreferences.setMockInitialValues({});
      final d = await Db.db;
      await d.delete('follows');
      await d.delete('profiles');
    });

    test('a Main profile is created on first use', () async {
      final ps = await FollowStore.profiles();
      expect(ps.map((p) => p.name), ['Main']);
      await FollowStore.load();
      expect(FollowStore.active.value, ps.first.id);
    });

    test('add skips duplicates case-insensitively; profiles stay separate', () async {
      final main = (await FollowStore.profiles()).first.id;
      final art = await FollowStore.createProfile('Art');
      final a = parseFollowList('r/pics r/aww u/spez').follows;
      expect(await FollowStore.add(main, a), 3);
      expect(await FollowStore.add(main, parseFollowList('r/PICS r/new_one').follows), 1);
      expect(await FollowStore.add(art, parseFollowList('r/EarthPorn').follows), 1);
      expect((await FollowStore.follows(main)).map((f) => f.label), ['r/aww', 'r/new_one', 'r/pics', 'u/spez']);
      expect((await FollowStore.follows(art)).map((f) => f.label), ['r/EarthPorn']);
    });

    test('remove and delete profile only touch that profile', () async {
      final ps = await FollowStore.profiles();
      final main = ps.first.id, art = ps.last.id;
      await FollowStore.remove(main, const Follow(FollowKind.sub, 'AWW'));
      expect((await FollowStore.follows(main)).map((f) => f.label), ['r/new_one', 'r/pics', 'u/spez']);
      expect(await FollowStore.deleteProfile(art), isTrue);
      expect(await FollowStore.follows(art), isEmpty);
      expect((await FollowStore.follows(main)).length, 3);
      expect(await FollowStore.deleteProfile(main), isFalse, reason: 'the last profile stays');
    });

    testWidgets('import screen: paste, preview counts, save into the profile', (t) async {
      final id = await t.runAsync(() async => (await FollowStore.profiles()).first.id);
      await t.pumpWidget(MaterialApp(
        home: Builder(builder: (c) => Scaffold(body: TextButton(onPressed: () => Navigator.push(c, MaterialPageRoute(builder: (_) => ImportScreen(profile: id!))), child: const Text('go')))),
      ));
      await t.tap(find.text('go'));
      await t.pumpAndSettle();
      await t.enterText(find.byKey(const Key('import-text')), 'https://old.reddit.com/r/imp_a+imp_b+u_imp-user/ r/imp_a !!bad!!');
      await t.pump();
      expect(find.text('Found 2 subreddits and 1 users · 1 skipped'), findsOneWidget);
      await t.runAsync(() => Future.delayed(const Duration(milliseconds: 200))); // profiles load
      await t.pump();
      await t.tap(find.byKey(const Key('import-save')));
      // Saving is real database work: wait until the screen has closed (up to 10 s), not a fixed time.
      for (var i = 0; i < 50 && find.text('go').evaluate().isEmpty; i++) {
        await t.runAsync(() => Future.delayed(const Duration(milliseconds: 200)));
        await t.pump();
      }
      await t.pumpAndSettle();
      final fs = await t.runAsync(() => FollowStore.follows(id!));
      expect(fs!.map((f) => f.label), containsAll(['r/imp_a', 'r/imp_b', 'u/imp-user']));
      expect(find.text('go'), findsOneWidget, reason: 'screen closes after saving');
    });

    test('remove entries also in another list: only this list changes; r/u_name matches u/name', () async {
      final a = await FollowStore.createProfile('Dupes A');
      final b = await FollowStore.createProfile('Dupes B');
      await FollowStore.add(a, parseFollowList('r/sample_one r/Sample_Two r/sample_only_a u/sample_user r/u_sample_other').follows);
      await FollowStore.add(b, parseFollowList('r/SAMPLE_ONE r/sample_two u/sample_other r/u_sample_user r/sample_only_b').follows);
      // parseFollowList turns r/u_name into u/name; add the profile-space form directly to cover it too.
      await FollowStore.add(a, const [Follow(FollowKind.sub, 'u_sample_third')]);
      await FollowStore.add(b, const [Follow(FollowKind.user, 'sample_third')]);
      final dupes = await FollowStore.alsoIn(a, b);
      expect(dupes.map((f) => f.key).toSet(), {'r/sample_one', 'r/sample_two', 'u/sample_user', 'u/sample_other', 'r/u_sample_third'});
      expect(await FollowStore.alsoIn(a, a), isEmpty, reason: 'a list against itself');
      expect(await FollowStore.removeAll(a, dupes), 5);
      expect((await FollowStore.follows(a)).map((f) => f.label), ['r/sample_only_a']);
      expect((await FollowStore.follows(b)).length, 6, reason: 'the other list is not changed');
      expect(await FollowStore.alsoIn(a, b), isEmpty);
    });

    test('rename profile', () async {
      final main = (await FollowStore.profiles()).first.id;
      await FollowStore.renameProfile(main, 'Everything');
      expect((await FollowStore.profiles()).first.name, 'Everything');
    });

    testWidgets('tapping a list entry opens that user or subreddit in Deep Search', (t) async {
      final id = await t.runAsync(() async => (await FollowStore.profiles()).first.id);
      Future<void> open() async {
        await t.pumpWidget(MaterialApp(
          home: Builder(builder: (c) => Scaffold(body: TextButton(onPressed: () => Navigator.push(c, MaterialPageRoute(builder: (_) => FollowsScreen(profile: id))), child: const Text('go')))),
        ));
        await t.tap(find.text('go'));
        await t.pumpAndSettle();
        for (var i = 0; i < 50 && find.byKey(const Key('channel-u/spez')).evaluate().isEmpty; i++) {
          await t.runAsync(() => Future.delayed(const Duration(milliseconds: 100)));
          await t.pump();
        }
      }

      mainTab.value = 0;
      await open();
      await t.tap(find.byKey(const Key('channel-u/spez')));
      await t.pumpAndSettle();
      expect(deepSource.value, 'deep:spez');
      expect(mainTab.value, 1);
      expect(find.text('go'), findsOneWidget, reason: 'the list screen closes');

      await open();
      await t.tap(find.byKey(const Key('channel-r/pics')));
      await t.pumpAndSettle();
      expect(deepSource.value, subKey('pics'));
    });

    testWidgets('Back from a page opened from the list reopens the list where it was', (t) async {
      final id = await t.runAsync(() async => (await FollowStore.profiles()).first.id);
      ListSpot? reopened;
      ListBack.reopen = (s) => reopened = s;
      deepSource.value = 'fol:$id';
      deepPrev.value = null;
      deepReturn.value = null;
      mainTab.value = 1;
      await t.pumpWidget(MaterialApp(
        home: Builder(builder: (c) => Scaffold(body: TextButton(onPressed: () => Navigator.push(c, MaterialPageRoute(builder: (_) => FollowsScreen(profile: id, initialSort: 'post'))), child: const Text('go')))),
      ));
      await t.tap(find.text('go'));
      await t.pumpAndSettle();
      for (var i = 0; i < 50 && find.byKey(const Key('channel-u/spez')).evaluate().isEmpty; i++) {
        await t.runAsync(() => Future.delayed(const Duration(milliseconds: 100)));
        await t.pump();
      }
      await t.tap(find.byKey(const Key('channel-u/spez')));
      await t.pumpAndSettle();
      expect(deepSource.value, 'deep:spez');

      expect(ListBack.back(), isTrue);
      await t.pump();
      expect(deepSource.value, 'fol:$id', reason: 'the Following page under the list comes back');
      expect(mainTab.value, 1);
      expect(reopened?.profile, id, reason: 'and the list opens again on top of it');
      expect(reopened?.sortBy, 'post', reason: 'sorted the same way');
      expect(ListBack.back(), isFalse, reason: 'only once');
    });

    test('Back from somewhere else is not taken by the list', () {
      ListBack.reset();
      deepSource.value = 'fol:1';
      mainTab.value = 1;
      ListBack.leaving(1, 0, 'name', null);
      deepSource.value = 'deep:sample_user';
      ListBack.opened();
      deepSource.value = 'deep:sample_other'; // went on to another page
      expect(ListBack.back(), isFalse);
    });
  });
}
