import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hobee/app_active.dart';
import 'package:hobee/following.dart';
import 'package:hobee/posts_view.dart';

void main() {
  setUp(PageLoad.reset);

  testWidgets('the ring spins only while its own page loads', (t) async {
    await t.pumpWidget(const MaterialApp(home: Scaffold(body: Row(children: [PageLoadRing('sr:sample_sub_one')]))));
    expect(find.byKey(const Key('page-loading')), findsNothing);

    final other = Completer<void>();
    final otherRun = PageLoad.run(() => other.future, source: 'deep:sample_user');
    await t.pump();
    expect(find.byKey(const Key('page-loading')), findsNothing, reason: 'another page is loading, not this one');

    final first = Completer<void>(), second = Completer<void>();
    final a = PageLoad.run(() => first.future, source: 'sr:sample_sub_one');
    final b = PageLoad.run(() => second.future, source: 'sr:sample_sub_one');
    await t.pump();
    expect(find.byKey(const Key('page-loading')), findsOneWidget);

    first.complete();
    await a;
    await t.pump();
    expect(find.byKey(const Key('page-loading')), findsOneWidget, reason: 'a second load is still running');

    second.complete();
    await b;
    await t.pump();
    expect(find.byKey(const Key('page-loading')), findsNothing);

    other.complete();
    await otherRun;
    expect(PageLoad.loading.value, isEmpty);
  });

  test('a failed load still clears the ring', () async {
    await expectLater(PageLoad.run(() => Future<void>.error(Exception('x')), source: 'sr:sample_sub_two'), throwsException);
    expect(PageLoad.loading.value, isEmpty);
  });

  testWidgets('the Following page ring fills up while its own round runs, without redrawing all the time', (t) async {
    await t.pumpWidget(const MaterialApp(home: Scaffold(body: Row(children: [FollowingLoadRing('fol:1')]))));
    expect(find.byKey(const Key('following-loading')), findsNothing);
    FollowingRefresher.active.value = 'fol:2';
    await t.pump();
    expect(find.byKey(const Key('following-loading')), findsNothing, reason: 'another list');
    FollowingRefresher.active.value = 'fol:1';
    await t.pump();
    expect(find.byKey(const Key('following-loading')), findsOneWidget);
    double? shown() => t.widget<CircularProgressIndicator>(find.byType(CircularProgressIndicator)).value;
    expect(t.binding.hasScheduledFrame, isFalse, reason: 'nothing moves between two pages');
    FollowingRefresher.progress.value = 0.5;
    await t.pump();
    expect(shown(), 0.5);
    expect(t.binding.hasScheduledFrame, isFalse);
    FollowingRefresher.stop();
    await t.pump();
    expect(find.byKey(const Key('following-loading')), findsNothing, reason: 'stopping clears it');
  });
}
