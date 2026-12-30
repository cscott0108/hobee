import 'package:flutter_test/flutter_test.dart';
import 'package:hobee/filters.dart';
import 'package:hobee/source_bar.dart';
import 'package:shared_preferences/shared_preferences.dart';

// The grid's "text posts" buttons lend the Card layout; it used to stay for every page, also after a restart.
void main() {
  test('Card is lent for text posts only, and never saved', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
    final sp = await SharedPreferences.getInstance();
    await loadFilterPrefs();
    Future<void> tick() => Future<void>.delayed(Duration.zero);
    final src0 = currentSource.value;
    addTearDown(() => currentSource.value = src0);

    // Another filter: back to the grid.
    mediaFilter.value = TypeFilter.just(MediaFilter.text);
    lendTextLayout();
    expect(postLayout.value, PostLayout.card);
    expect(sp.getInt('postLayout') ?? PostLayout.gallery.index, PostLayout.gallery.index);
    mediaFilter.value = const TypeFilter();
    await tick();
    expect(postLayout.value, PostLayout.gallery);

    // Another page: back to the grid.
    mediaFilter.value = TypeFilter.just(MediaFilter.text);
    lendTextLayout();
    currentSource.value = 'fol:1';
    await tick();
    expect(postLayout.value, PostLayout.gallery);

    // A search's text matches: until the search is cleared.
    mediaFilter.value = const TypeFilter();
    searchQuery.value = 'word';
    lendTextLayout();
    searchQuery.value = 'words';
    await tick();
    expect(postLayout.value, PostLayout.card);
    searchQuery.value = '';
    await tick();
    expect(postLayout.value, PostLayout.gallery);

    // Picked by hand meanwhile: stays, and is saved.
    mediaFilter.value = TypeFilter.just(MediaFilter.text);
    lendTextLayout();
    applyLayout(PostLayout.card);
    mediaFilter.value = const TypeFilter();
    await tick();
    expect(postLayout.value, PostLayout.card);
    expect(sp.getInt('postLayout'), PostLayout.card.index);
    applyLayout(PostLayout.gallery);
  });
}
