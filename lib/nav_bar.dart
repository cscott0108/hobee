import 'package:flutter/material.dart';
import 'glass.dart';

/// Compact floating glass pill. The system bottom inset is applied only OUTSIDE the pill as margin.
class HobeeNavBar extends StatelessWidget {
  final int selected;
  final ValueChanged<int> onSelect;
  final Color accent;
  /// Small grey text beside the bar (Home shows the version, so you can see an update took).
  final String? note;
  const HobeeNavBar({super.key, required this.selected, required this.onSelect, required this.accent, this.note});

  static const height = 56.0;
  static const _items = [
    (Icons.home_outlined, Icons.home, 'Home'),
    (Icons.manage_search_outlined, Icons.manage_search, 'Deep'),
    (Icons.search_outlined, Icons.search, 'Search'),
    (Icons.settings_outlined, Icons.settings, 'Settings'),
  ];

  @override
  Widget build(BuildContext context) {
    final inset = MediaQuery.viewPaddingOf(context).bottom;
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: EdgeInsets.fromLTRB(24, 0, 24, inset + (note == null ? 8 : 2)),
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        Center(
        heightFactor: 1,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 248),
          child: Glass(
            radius: BorderRadius.circular(height / 2),
            shadow: true,
            child: SizedBox(
              height: height,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 6),
                child: Row(children: [
                  for (var i = 0; i < _items.length; i++)
                    Expanded(
                      child: Semantics(
                        button: true,
                        selected: i == selected,
                        label: _items[i].$3,
                        child: Tooltip(
                          message: _items[i].$3,
                          child: InkWell(
                            customBorder: const StadiumBorder(),
                            onTap: () => onSelect(i),
                            child: Center(child: _tile(i, cs)),
                          ),
                        ),
                      ),
                    ),
                ]),
              ),
            ),
          ),
        ),
      ),
        // Under the bar, centred, clear of the buttons.
        if (note != null)
          Padding(
            padding: const EdgeInsets.only(top: 2),
            child: Text(note!, key: const Key('nav-note'), style: TextStyle(fontSize: 10, height: 1.2, color: cs.onSurfaceVariant.withValues(alpha: 0.7))),
          ),
      ]),
    );
  }

  Widget _tile(int i, ColorScheme cs) {
    final sel = i == selected;
    final (off, on, _) = _items[i];
    return AnimatedContainer(
      duration: const Duration(milliseconds: 180),
      height: 40,
      width: 48,
      decoration: ShapeDecoration(shape: const StadiumBorder(), color: sel ? accent.withValues(alpha: 0.16) : Colors.transparent),
      child: Icon(sel ? on : off, size: 22, color: sel ? accent : cs.onSurfaceVariant),
    );
  }
}
