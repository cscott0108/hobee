import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hobee/models.dart';
import 'package:hobee/nav.dart';
import 'package:hobee/viewer.dart';
import 'package:hobee/viewer_back.dart';

Entry _entry(String id) {
  final m = MediaItem(MediaType.image, 'https://i.redd.it/$id.jpg', 'https://t/$id.jpg');
  return Entry(Post(id, 't', 's', 'a', '/p', 0, [m], const {}), m, 0);
}

void main() {
  final reopened = <(String, int)>[];
  setUp(() {
    ViewerBack.reset();
    reopened.clear();
    ViewerBack.reopen = (es, i) => reopened.add((es.first.post.id, i));
    mainTab.value = 0;
    deepSource.value = null;
    deepPrev.value = null;
    deepReturn.value = null;
  });

  /// Opens [to] from a viewer showing [es] at [i], the way openAuthor / openSubreddit do.
  void openFromViewer(List<Entry> es, int i, String to, {bool fromSub = false}) {
    final owner = Object();
    ViewerBack.register(owner, () => (entries: es, index: i));
    final s = ViewerBack.leaving();
    ViewerBack.unregister(owner); // the viewer closes
    if (fromSub) deepReturn.value = deepSource.value;
    deepSource.value = to;
    mainTab.value = 1;
    ViewerBack.opened(s);
  }

  testWidgets('Following → picture → subreddit → picture → user goes back the same way', (t) async {
    final feed = [_entry('f1'), _entry('f2')];
    final sub = [_entry('s1'), _entry('s2'), _entry('s3')];
    openFromViewer(feed, 1, 'sr:pics'); // from the Following feed (Home tab)
    openFromViewer(sub, 2, 'deep:amy', fromSub: true);

    var subRestored = 0;
    bool backToSub() {
      subRestored++;
      deepSource.value = deepReturn.value;
      deepReturn.value = null;
      return true;
    }

    expect(ViewerBack.back(backToSub: backToSub), isTrue); // back from the user
    await t.pumpWidget(const SizedBox()); // a frame: the viewer reopens after it
    expect(deepSource.value, 'sr:pics');
    expect(subRestored, 1, reason: 'the subreddit results come back as they were');
    expect(reopened.last, ('s1', 2));

    expect(ViewerBack.back(backToSub: backToSub), isTrue); // the viewer closed; back from the subreddit
    await t.pumpWidget(const SizedBox()); // a frame: the viewer reopens after it
    expect(mainTab.value, 0);
    expect(reopened.last, ('f1', 1));
    expect(ViewerBack.back(backToSub: backToSub), isFalse, reason: 'nothing left: normal back');
  });

  test('no viewer open: nothing is remembered', () {
    expect(ViewerBack.leaving(), isNull);
    deepSource.value = 'deep:amy';
    mainTab.value = 1;
    expect(ViewerBack.back(backToSub: () => false), isFalse);
  });

  test('a page you reached another way does not reopen an old picture', () {
    openFromViewer([_entry('f1')], 0, 'sr:pics');
    deepSource.value = 'deep:bob'; // went somewhere else since
    expect(ViewerBack.back(backToSub: () => false), isFalse);
  });

  test('keeps at most the last 10 steps', () {
    for (var n = 0; n < 15; n++) {
      openFromViewer([_entry('x$n')], 0, 'sr:s$n');
    }
    expect(ViewerBack.stack.length, ViewerBack.max);
    expect(ViewerBack.stack.first.entries.first.post.id, 'x5');
  });
}
