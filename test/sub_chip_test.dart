import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hobee/nav.dart';
import 'package:hobee/sub_search.dart';
import 'package:hobee/sub_users.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    deepSource.value = 'fol:1';
    deepReturn.value = null;
    deepPrev.value = null;
    mainTab.value = 0;
  });

  // The viewer is a pushed page; the chip closes it and switches to Deep Search.
  Future<void> openViewerWith(WidgetTester t, Widget chip) async {
    await t.pumpWidget(MaterialApp(home: Builder(
      builder: (c) => Scaffold(
        body: TextButton(
          onPressed: () => Navigator.push(c, MaterialPageRoute(builder: (_) => Scaffold(backgroundColor: Colors.black, body: Center(child: chip)))),
          child: const Text('open'),
        ),
      ),
    )));
    await t.tap(find.text('open'));
    await t.pumpAndSettle();
  }

  testWidgets('subreddit chip opens that subreddit; Back returns to the Following list', (t) async {
    await openViewerWith(t, const SubChip('sample_sub_two'));
    await t.tap(find.byKey(const Key('sub-chip')));
    await t.pumpAndSettle();
    expect(deepSource.value, subKey('sample_sub_two'));
    expect(mainTab.value, 1);
    expect(deepPrev.value, 'fol:1');
    expect(deepReturn.value, isNull, reason: 'the subreddit-results slot stays free');
    expect(find.text('open'), findsOneWidget, reason: 'the viewer page closed');
    expect(backToPrev(), isTrue);
    expect(deepSource.value, 'fol:1', reason: 'Back returns to the Following list');
    expect(deepPrev.value, isNull);
  });

  testWidgets("a user's profile space (u_name) opens as a subreddit, not the user", (t) async {
    await openViewerWith(t, const SubChip('u_sample-channel'));
    await t.tap(find.byKey(const Key('sub-chip')));
    await t.pumpAndSettle();
    expect(deepSource.value, subKey('u_sample-channel'), reason: 'only the profile posts; hyphens allowed');
    expect(mainTab.value, 1);
    expect(deepReturn.value, isNull);
    expect(deepPrev.value, 'fol:1', reason: 'Back returns to the Following list');
  });

  test('profile spaces pass the subreddit check; hyphens only after u_', () {
    expect(validSub.hasMatch('u_sample-channel'), isTrue);
    expect(validSub.hasMatch('U_sample_channel'), isTrue);
    expect(validSub.hasMatch('sample-sub'), isFalse);
    expect(validSub.hasMatch('u_bad name'), isFalse);
  });

  testWidgets('an invalid name does nothing', (t) async {
    await openViewerWith(t, const SubChip('bad name!'));
    await t.tap(find.byKey(const Key('sub-chip')));
    await t.pumpAndSettle();
    expect(deepSource.value, 'fol:1');
    expect(mainTab.value, 0);
  });

  test('grid tiles name the subreddit only in mixed feeds', () {
    expect(showTileSub('fol:1', 'sample_sub_one'), isTrue, reason: 'Following list');
    expect(showTileSub('deep:amy', 'pics'), isTrue, reason: 'a profile');
    expect(showTileSub('u/amy', 'pics'), isTrue);
    expect(showTileSub('r/pics', 'pics'), isFalse, reason: 'inside one subreddit');
    expect(showTileSub(subKey('pics'), 'pics'), isFalse, reason: 'subreddit results');
    expect(showTileSub('fol:1', 'u_amy'), isFalse, reason: "a user's own profile space");
    expect(showTileSub('fol:1', ''), isFalse);
  });

  testWidgets('the tile label reads r/name', (t) async {
    await t.pumpWidget(const MaterialApp(home: Scaffold(body: Center(child: TileSub('sample_sub_one')))));
    expect(find.text('r/sample_sub_one'), findsOneWidget);
  });
}
