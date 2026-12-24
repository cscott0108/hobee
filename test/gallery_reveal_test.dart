import 'package:flutter_test/flutter_test.dart';
import 'package:hobee/gallery_reveal.dart';

void main() {
  testWidgets("a gallery's tiles show only once every tile on screen has its picture", (t) async {
    final a = GalleryReveal.join('g1'), b = GalleryReveal.join('g1'), c = GalleryReveal.join('g1');
    a.ready();
    b.ready();
    await t.pump();
    expect(a.shown.value, isFalse, reason: 'one picture is still loading');
    c.ready();
    await t.pump();
    expect(a.shown.value, isTrue);
    expect(c.shown.value, isTrue, reason: 'the whole post shows at once');
    for (final x in [a, b, c]) {
      x.leave();
    }
    expect(GalleryReveal.open, 0, reason: 'a gallery scrolled away is forgotten');
  });

  testWidgets('a slow picture holds the others back for at most maxWait', (t) async {
    final a = GalleryReveal.join('g2'), b = GalleryReveal.join('g2');
    await t.pump(const Duration(seconds: 5));
    expect(a.shown.value, isFalse, reason: 'nothing loaded yet: the wait starts with the first picture');
    a.ready();
    await t.pump(GalleryReveal.maxWait - const Duration(milliseconds: 100));
    expect(a.shown.value, isFalse);
    await t.pump(const Duration(milliseconds: 200));
    expect(a.shown.value, isTrue, reason: 'b never loaded, a shows anyway');
    a.leave();
    b.leave();
  });

  testWidgets('a tile leaving before its picture loads no longer holds the rest', (t) async {
    final a = GalleryReveal.join('g3'), b = GalleryReveal.join('g3');
    a.ready();
    await t.pump();
    expect(a.shown.value, isFalse);
    b.leave();
    await t.pump();
    expect(a.shown.value, isTrue);
    a.leave();
    expect(GalleryReveal.open, 0);
  });
}
