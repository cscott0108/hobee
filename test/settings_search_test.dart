import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hobee/settings.dart';

void main() {
  const a = SettingsHead('Viewing', Icons.photo_outlined);
  const theme = SettingsRow('theme dark light auto mode', Text('Theme'));
  const awake = SettingsRow('keep screen on awake brightness', Text('Keep screen on'));
  const b = SettingsHead('Sources', Icons.cloud_outlined);
  const fast = SettingsRow('my own redlib fast catch-up keep fresh', Text('Fast catch-up'));
  const lock = SettingsRow('app lock pin', Text('App lock'), secret: 'panic profile');
  const flip = SettingsRow('', Text('Flip face down to hide'), secret: 'flip face down|covered and dark');
  const plain = Text('not searchable');
  final rows = <Widget>[a, theme, awake, b, fast, lock, flip, plain];

  test('an empty search keeps every row', () {
    expect(settingsMatching('', rows), rows);
    expect(settingsMatching('   ', rows), rows);
  });

  test('keeps matching rows and only the section titles above them', () {
    expect(settingsMatching('Keep', rows), [a, awake, b, fast]);
    expect(settingsMatching('fast', rows), [b, fast]);
    expect(settingsMatching('screen awake', rows), [a, awake]);
    expect(settingsMatching('DARK', rows), [a, theme]);
  });

  test('every word of the search has to match', () {
    expect(settingsMatching('screen redlib', rows).single.key, const Key('settings-no-match'));
  });

  test('hide gestures and the panic profile only turn up by their full names', () {
    expect(settingsMatching('hide', rows).single.key, const Key('settings-no-match'));
    expect(settingsMatching('panic', rows).single.key, const Key('settings-no-match'));
    expect(settingsMatching('panic profile', rows), [b, lock]);
    expect(settingsMatching('flip face down', rows), [b, flip]);
    expect(settingsMatching('Covered and dark', rows), [b, flip]);
  });

  testWidgets('a row shows its child', (t) async {
    await t.pumpWidget(const MaterialApp(home: Scaffold(body: theme)));
    expect(find.text('Theme'), findsOneWidget);
  });
}
