import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hobee/nav_bar.dart';
import 'package:hobee/updater.dart';

void main() {
  testWidgets('Home shows the version beside the tab bar; other tabs don\'t', (t) async {
    Widget app(String? note) => MaterialApp(
        home: Scaffold(bottomNavigationBar: HobeeNavBar(selected: 0, accent: Colors.red, onSelect: (_) {}, note: note)));
    await t.pumpWidget(app(versionLabel));
    expect(find.text(versionLabel), findsOneWidget);
    expect(versionLabel, startsWith('1.'), reason: 'version first, then the build number when CI set one');
    await t.pumpWidget(app(null));
    expect(find.byKey(const Key('nav-note')), findsNothing);
  });
}
