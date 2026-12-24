import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hobee/filters.dart' as filters show matches;
import 'package:hobee/filters.dart' hide matches;
import 'package:hobee/models.dart';
import 'package:shared_preferences/shared_preferences.dart';

MediaItem item(MediaType t, String id) => MediaItem(t, 'https://i.redd.it/$id.jpg', 'https://thumbs.example/$id.jpg');
Post post(String id, List<MediaItem> media) => Post(id, 'title', 'sample_sub', 'sample_user', '/p', 1700000000, media, const {});

void main() {
  final all = [
    post('pic', [item(MediaType.image, 'a')]),
    post('vid', [item(MediaType.video, 'b')]),
    post('gif', [item(MediaType.gif, 'c')]),
    post('gal', [item(MediaType.image, 'd'), item(MediaType.image, 'e')]),
    post('txt', const []),
  ];
  List<String> shown() => [for (final p in filterAndCount(all)) p.id];

  setUp(clearFilters);
  tearDown(clearFilters);

  test('a tap goes off, only, hidden, off; All clears', () {
    var f = const TypeFilter().tap(MediaFilter.videos);
    expect(f, const TypeFilter(only: {MediaFilter.videos}));
    f = f.tap(MediaFilter.videos);
    expect(f, const TypeFilter(hide: {MediaFilter.videos}));
    expect(f.tap(MediaFilter.videos).isAll, isTrue);
    f = f.tap(MediaFilter.images);
    expect(f, const TypeFilter(only: {MediaFilter.images}, hide: {MediaFilter.videos}), reason: 'types combine');
    expect(f.tap(MediaFilter.all).isAll, isTrue);
  });

  test('hiding videos keeps pictures and galleries; shown types add up', () {
    expect(shown(), ['pic', 'vid', 'gif', 'gal'], reason: 'All: everything with media');
    mediaFilter.value = const TypeFilter(hide: {MediaFilter.videos});
    expect(shown(), ['pic', 'gal']);
    expect(all.where(filters.matches).map((p) => p.id), ['pic', 'gal']);
    expect(chipCounts.value[MediaFilter.videos], 2, reason: 'the chip still says how many there are');
    expect(anyFilter, isTrue);
    mediaFilter.value = const TypeFilter(only: {MediaFilter.images, MediaFilter.galleries});
    expect(shown(), ['pic', 'gal']);
    mediaFilter.value = const TypeFilter(only: {MediaFilter.images, MediaFilter.text});
    expect(shown(), ['pic', 'txt']);
    expect(textish, isFalse, reason: 'pictures are asked for too, so the grid still shows them');
    mediaFilter.value = TypeFilter.just(MediaFilter.text);
    expect(textish, isTrue);
  });

  testWidgets('the chips: green, then red and crossed out, then off', (t) async {
    await t.pumpWidget(const MaterialApp(home: Scaffold(body: FilterBar())));
    final chip = find.byKey(const Key('type-videos'));
    Finder icon(IconData i) => find.descendant(of: chip, matching: find.byIcon(i));
    Future<void> tap() async {
      await t.tap(chip);
      await t.pumpAndSettle();
    }

    await tap();
    expect(mediaFilter.value, const TypeFilter(only: {MediaFilter.videos}));
    expect(icon(Icons.check), findsOneWidget);
    await tap();
    expect(mediaFilter.value, const TypeFilter(hide: {MediaFilter.videos}));
    expect(icon(Icons.block), findsOneWidget);
    final label = t.widget<Text>(find.descendant(of: chip, matching: find.byType(Text)));
    expect(label.style?.decoration, TextDecoration.lineThrough);
    await tap();
    expect(mediaFilter.value.isAll, isTrue);
  });

  test('the choice is saved, an old single choice still loads, and bad values are ignored', () async {
    SharedPreferences.setMockInitialValues({'filters.main': '{"m":${MediaFilter.videos.index}}'});
    await loadFilterPrefs();
    expect(mediaFilter.value, const TypeFilter(only: {MediaFilter.videos}), reason: 'saved by an older version');

    mediaFilter.value = const TypeFilter(only: {MediaFilter.images}, hide: {MediaFilter.videos});
    final sp = await SharedPreferences.getInstance();
    final saved = sp.getString('filters.main')!;
    expect(jsonDecode(saved), containsPair('hide', [MediaFilter.videos.index]));

    mediaFilter.value = const TypeFilter();
    SharedPreferences.setMockInitialValues({'filters.main': saved});
    await loadFilterPrefs();
    expect(mediaFilter.value, const TypeFilter(only: {MediaFilter.images}, hide: {MediaFilter.videos}));

    SharedPreferences.setMockInitialValues({'filters.main': '{"only":[99,"x",0],"hide":[2,-1]}'});
    await loadFilterPrefs();
    expect(mediaFilter.value, const TypeFilter(hide: {MediaFilter.videos}));
  });
}
