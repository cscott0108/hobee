import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show ScrollCacheExtent;
import 'package:flutter_test/flutter_test.dart';
import 'package:hobee/masonry.dart';

int live = 0;

class _Tile extends StatefulWidget {
  const _Tile();
  @override
  State<_Tile> createState() => _TileState();
}

class _TileState extends State<_Tile> {
  @override
  void initState() {
    super.initState();
    live++;
  }

  @override
  void dispose() {
    live--;
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => const ColoredBox(color: Colors.grey);
}

void main() {
  testWidgets('blocks scrolled far past let go of their tiles', (t) async {
    final sc = ScrollController();
    await t.pumpWidget(MaterialApp(
      home: CustomScrollView(controller: sc, scrollCacheExtent: const ScrollCacheExtent.pixels(600), slivers: [
        for (var b = 0; b < 60; b++) masonrySliver(const [1.0, 1.5, 0.8, 1.2, 1.0], 3, (_) => const _Tile()),
      ]),
    ));
    final atTop = live;
    for (var i = 0; i < 40; i++) {
      sc.jumpTo(sc.offset + 400);
      await t.pump();
    }
    expect(sc.offset, greaterThan(10000));
    expect(live, lessThanOrEqualTo(atTop + 6), reason: 'about the same tiles live as at the top, not one per column per block passed');
  });
}
