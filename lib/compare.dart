import 'dart:ui' as ui;
import 'package:flutter/material.dart';
import 'clean_image.dart' show withRedditOriginals;
import 'saved.dart' show isLocalPath;
import 'viewer.dart' show viewerMaxPx, viewerProvider;

/// One picture of a comparison: [full] addresses are tried in order, then the small [previews].
class CompareSide {
  final String label, detail;
  final List<String> full, previews;

  /// A GIF: shown as it is, moving.
  final bool animated;

  /// A video's still picture.
  final bool still;
  const CompareSide(this.label, {required this.full, this.previews = const [], this.detail = '', this.animated = false, this.still = false});
}

/// What loaded for a side: the first address that answers.
class _Pic extends ChangeNotifier {
  final CompareSide side;
  final int maxPx;
  final ImageProvider Function(String url, int maxPx) providerFor;
  late final List<String> _urls = {...withRedditOriginals(side.full), ...side.previews}.where((u) => u.isNotEmpty).toList();
  int _i = 0;
  ImageProvider? provider;
  int width = 0, height = 0;

  /// The picture may be larger than what was decoded (big ones are scaled down to fit the phone's memory).
  bool capped = false;
  bool preview = false;
  ImageStream? _stream;
  ImageStreamListener? _listener;
  bool _gone = false;

  _Pic(this.side, this.maxPx, this.providerFor) {
    _next();
  }

  bool get failed => provider == null && _i >= _urls.length;

  void _next() {
    if (_i >= _urls.length) {
      if (!_gone) notifyListeners();
      return;
    }
    final u = _urls[_i];
    final p = providerFor(u, maxPx);
    final s = p.resolve(ImageConfiguration.empty);
    final l = ImageStreamListener((info, _) {
      final w = info.image.width, h = info.image.height;
      info.dispose();
      _drop();
      if (_gone) return;
      provider = p;
      width = w;
      height = h;
      capped = (w > h ? w : h) >= maxPx;
      preview = !side.still && side.previews.contains(u) && !side.full.contains(u);
      notifyListeners();
      if (capped && isLocalPath(u)) _fileSize(u);
    }, onError: (_, _) {
      _drop();
      if (_gone) return;
      _i++;
      _next();
    });
    _stream = s;
    _listener = l;
    s.addListener(l);
  }

  /// A saved file's true size, from its header.
  Future<void> _fileSize(String path) async {
    try {
      final b = await ui.ImmutableBuffer.fromFilePath(path);
      final d = await ui.ImageDescriptor.encoded(b);
      final (w, h) = (d.width, d.height);
      d.dispose();
      b.dispose();
      if (_gone) return;
      final turned = (w > h) != (width > height); // a rotated photo: the header has its sides swapped
      width = turned ? h : w;
      height = turned ? w : h;
      capped = false;
      notifyListeners();
    } catch (_) {}
  }

  String get size => provider == null
      ? (failed ? 'Couldn\'t load' : 'Loading…')
      : '${side.still ? 'Video still · ' : preview ? 'Small preview only · ' : ''}$width × $height${capped ? ' or larger' : ''}';

  void _drop() {
    final l = _listener;
    if (l != null) _stream?.removeListener(l);
    _stream = null;
    _listener = null;
  }

  @override
  void dispose() {
    _gone = true;
    _drop();
    super.dispose();
  }
}

/// Two pictures at full size, to tell whether they're the same: side by side (zooming and moving together), or both
/// in the same place, where a tap switches between them. Returns true (download anyway) or false (cancel) when
/// [decide] shows those buttons; null when closed with Back.
class CompareScreen extends StatefulWidget {
  final CompareSide a, b;
  final bool decide;

  /// Test seam: the picture for an address.
  final ImageProvider Function(String url, int maxPx)? providerFor;
  const CompareScreen(this.a, this.b, {super.key, this.decide = false, this.providerFor});
  @override
  State<CompareScreen> createState() => _CompareScreenState();
}

class _CompareScreenState extends State<CompareScreen> {
  final _zoom = TransformationController();
  _Pic? _a, _b;
  bool _flip = false, _second = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_a != null) return;
    ImageProvider load(CompareSide s, String u, int px) => widget.providerFor?.call(u, px) ?? viewerProvider(u, px, animated: s.animated);
    final px = viewerMaxPx(context);
    _a = _Pic(widget.a, px, (u, m) => load(widget.a, u, m));
    _b = _Pic(widget.b, px, (u, m) => load(widget.b, u, m));
  }

  @override
  void dispose() {
    _a?.dispose();
    _b?.dispose();
    _zoom.dispose();
    super.dispose();
  }

  void _mode(bool flip) => setState(() {
        _flip = flip;
        _zoom.value = Matrix4.identity(); // the picture's place on screen changes
      });

  Widget _image(_Pic p) => p.provider != null
      ? Image(image: p.provider!, fit: BoxFit.contain, gaplessPlayback: true, filterQuality: FilterQuality.medium)
      : Center(child: p.failed ? const Icon(Icons.image_not_supported_outlined, color: Colors.white54) : const CircularProgressIndicator());

  Widget _zoomable(Widget child) => ClipRect(
        child: InteractiveViewer(transformationController: _zoom, maxScale: 10, child: SizedBox.expand(child: child)),
      );

  Widget _caption(_Pic p) => Padding(
        padding: const EdgeInsets.fromLTRB(8, 6, 8, 6),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
          Text(p.side.label, style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w600)),
          Text(p.size, style: const TextStyle(color: Colors.white70, fontSize: 12)),
          if (p.side.detail.isNotEmpty)
            Text(p.side.detail, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(color: Colors.white54, fontSize: 12)),
        ]),
      );

  Widget _pane(_Pic p) => Expanded(
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [_caption(p), Expanded(child: _zoomable(_image(p)))]),
      );

  Widget _sideBySide(_Pic a, _Pic b) {
    // Wide pictures on an upright phone go one above the other, so both get the full width.
    final wide = a.width > a.height || (a.width == 0 && b.width > b.height);
    final stack = wide && MediaQuery.orientationOf(context) == Orientation.portrait;
    return Flex(
      direction: stack ? Axis.vertical : Axis.horizontal,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [_pane(a), const SizedBox(width: 2, height: 2), _pane(b)],
    );
  }

  Widget _flipView(_Pic a, _Pic b) => Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        _caption(_second ? b : a),
        Expanded(
          child: GestureDetector(
            key: const Key('compare-flip'),
            behavior: HitTestBehavior.opaque,
            onTap: () => setState(() => _second = !_second),
            // Both stay loaded, so switching is instant and the zoom stays.
            child: _zoomable(IndexedStack(index: _second ? 1 : 0, sizing: StackFit.expand, children: [_image(a), _image(b)])),
          ),
        ),
        const Padding(
          padding: EdgeInsets.all(4),
          child: Text('Tap the picture to switch', textAlign: TextAlign.center, style: TextStyle(color: Colors.white54, fontSize: 12)),
        ),
      ]);

  @override
  Widget build(BuildContext context) {
    final a = _a!, b = _b!;
    return Scaffold(
      key: const Key('compare-screen'),
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        title: const Text('Compare'),
        actions: [
          IconButton(tooltip: 'Reset zoom', icon: const Icon(Icons.zoom_out_map), onPressed: () => _zoom.value = Matrix4.identity()),
        ],
      ),
      body: SafeArea(
        child: Column(children: [
          Expanded(
            child: ListenableBuilder(listenable: Listenable.merge([a, b]), builder: (_, _) => _flip ? _flipView(a, b) : _sideBySide(a, b)),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: SegmentedButton<bool>(
              style: SegmentedButton.styleFrom(foregroundColor: Colors.white),
              segments: const [
                ButtonSegment(value: false, label: Text('Side by side')),
                ButtonSegment(value: true, label: Text('Flip')),
              ],
              selected: {_flip},
              onSelectionChanged: (s) => _mode(s.first),
            ),
          ),
          if (widget.decide)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: Row(mainAxisAlignment: MainAxisAlignment.end, children: [
                TextButton(key: const Key('compare-cancel'), onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')),
                const SizedBox(width: 8),
                FilledButton(key: const Key('compare-download'), onPressed: () => Navigator.pop(context, true), child: const Text('Download anyway')),
              ]),
            ),
        ]),
      ),
    );
  }
}
