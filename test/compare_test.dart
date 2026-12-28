import 'dart:ui' as ui;
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hobee/compare.dart';
import 'package:hobee/download_dupes.dart';
import 'package:hobee/download_dupes_ui.dart';
import 'package:hobee/models.dart';

/// Answers at once with [image], or fails when there is none.
class _Fake extends ImageProvider<_Fake> {
  final ui.Image? image;
  const _Fake(this.image);
  @override
  Future<_Fake> obtainKey(ImageConfiguration configuration) => SynchronousFuture(this);
  @override
  ImageStreamCompleter loadImage(_Fake key, ImageDecoderCallback decode) => OneFrameImageStreamCompleter(
      image == null ? Future<ImageInfo>.error(Exception('HTTP 404')) : SynchronousFuture(ImageInfo(image: image!.clone())));
}

void main() {
  Future<ui.Image> img(WidgetTester t, int w, int h) async => (await t.runAsync(() => createTestImage(width: w, height: h, cache: false)))!;

  Future<void> open(WidgetTester t, Map<String, ui.Image> web, {bool decide = false, void Function(bool?)? done}) async {
    await t.pumpWidget(MaterialApp(
      home: Builder(
        builder: (c) => TextButton(
          onPressed: () async {
            final r = await Navigator.push<bool>(
                c,
                MaterialPageRoute(
                    builder: (_) => CompareScreen(
                          const CompareSide('This one', full: ['https://x.example/a-full'], previews: ['https://x.example/a-small']),
                          const CompareSide('Earlier', full: ['https://x.example/b-full'], previews: ['https://x.example/b-small']),
                          decide: decide,
                          providerFor: (u, _) => _Fake(web[u]),
                        )));
            done?.call(r);
          },
          child: const Text('go'),
        ),
      ),
    ));
    await t.tap(find.text('go'));
    for (var i = 0; i < 8; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  testWidgets('shows both resolutions; a full-size picture that is gone falls back to its preview, and says so', (t) async {
    final a = await img(t, 30, 40), b = await img(t, 6, 8);
    await open(t, {'https://x.example/a-full': a, 'https://x.example/b-small': b});
    expect(find.text('30 × 40'), findsOneWidget);
    expect(find.text('Small preview only · 6 × 8'), findsOneWidget);
  });

  testWidgets('nothing loads: says so for each', (t) async {
    await open(t, {});
    expect(find.text('Couldn\'t load'), findsNWidgets(2));
  });

  testWidgets('side by side, both zoom together; reset undoes it', (t) async {
    final a = await img(t, 30, 40);
    await open(t, {'https://x.example/a-full': a, 'https://x.example/b-full': a});
    final vs = t.widgetList<InteractiveViewer>(find.byType(InteractiveViewer)).toList();
    expect(vs, hasLength(2));
    expect(identical(vs[0].transformationController, vs[1].transformationController), isTrue);
    vs[0].transformationController!.value = Matrix4.diagonal3Values(3, 3, 1);
    await t.pump();
    await t.tap(find.byTooltip('Reset zoom'));
    await t.pump();
    expect(vs[1].transformationController!.value, Matrix4.identity());
  });

  testWidgets('flip: a tap switches the picture in place and keeps the zoom', (t) async {
    final a = await img(t, 30, 40), b = await img(t, 20, 25);
    await open(t, {'https://x.example/a-full': a, 'https://x.example/b-full': b});
    await t.tap(find.text('Flip'));
    await t.pump(const Duration(milliseconds: 300));
    expect(find.text('30 × 40'), findsOneWidget);
    expect(find.text('20 × 25'), findsNothing);
    final z = t.widget<InteractiveViewer>(find.byType(InteractiveViewer)).transformationController!;
    z.value = Matrix4.diagonal3Values(2, 2, 1);
    await t.pump();
    await t.tap(find.byKey(const Key('compare-flip')));
    await t.pump(const Duration(milliseconds: 400));
    expect(find.text('20 × 25'), findsOneWidget);
    expect(z.value, Matrix4.diagonal3Values(2, 2, 1));
  });

  testWidgets('decide there: download anyway or cancel', (t) async {
    final a = await img(t, 30, 40);
    bool? got;
    await open(t, {'https://x.example/a-full': a, 'https://x.example/b-full': a}, decide: true, done: (r) => got = r);
    await t.tap(find.byKey(const Key('compare-download')));
    await t.pump(const Duration(seconds: 1));
    await t.pump(const Duration(seconds: 1));
    expect(got, isTrue);
  });

  testWidgets('from the duplicate window: opens, and the decision closes both', (t) async {
    final post = Post.fromJson({'id': 'n', 'title': 't', 'subreddit': 'sample_sub', 'author': 'sample_user', 'permalink': '/p', 'created_utc': 1700000000})!;
    final m = MediaItem(MediaType.image, 'https://i.redd.it/n.jpg', 'https://preview.redd.it/n.jpg');
    const d = DupMatch(kind: DupKind.similar, bits: 6, image: 'https://preview.redd.it/o.jpg', fullUrl: 'https://i.redd.it/o.jpg');
    bool? answer;
    await t.pumpWidget(MaterialApp(
      home: Builder(builder: (c) => TextButton(onPressed: () async => answer = await confirmDuplicate(c, m, post, d), child: const Text('go'))),
    ));
    Future<void> settle() async {
      for (var i = 0; i < 8; i++) {
        await t.pump(const Duration(milliseconds: 100));
      }
    }

    await t.tap(find.text('go'));
    await settle();
    await t.tap(find.byKey(const Key('dup-this')));
    await settle();
    expect(find.byKey(const Key('compare-screen')), findsOneWidget);
    await t.tap(find.byKey(const Key('compare-cancel')));
    await settle();
    expect(find.byKey(const Key('dup-dialog')), findsNothing);
    expect(answer, isFalse);
  });
}
