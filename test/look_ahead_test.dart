import 'package:flutter_test/flutter_test.dart';
import 'package:hobee/masonry.dart';

void main() {
  // Tiles every 100 points; screen 1000 tall at offset 2000; one screen built each way, two screens loaded ahead.
  final tops = {for (var i = 0; i < 100; i++) 't$i': i * 100.0};

  test('scrolling down loads the two screens past what is built, nearest first', () {
    final k = aheadOf(tops, 2000, 1000, true, built: 1000, ahead: 2000);
    expect(k.first, 't40', reason: 'screen ends at 3000, built to 4000');
    expect(k.last, 't59');
    expect(k.length, 20);
  });

  test('scrolling up loads above instead, nearest first; nothing below', () {
    final k = aheadOf(tops, 5000, 1000, false, built: 1000, ahead: 2000);
    expect(k.first, 't39', reason: 'built from 4000 up');
    expect(k.last, 't20');
    expect(k.every((x) => int.parse(x.substring(1)) < 40), isTrue);
  });

  test('near the top there is nothing above to load', () {
    expect(aheadOf(tops, 0, 1000, false, built: 1000, ahead: 2000), isEmpty);
  });
}
