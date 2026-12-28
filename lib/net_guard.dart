import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show AppLifecycleState, WidgetsBinding, WidgetsBindingObserver;
import 'package:shared_preferences/shared_preferences.dart';
import 'public_sources.dart' show RedlibConfig;

/// Wi-Fi safety (Phase 5b): Hobees only goes online by itself on trusted networks. On any other Wi-Fi it
/// fails closed: it pauses (default), routes its own traffic over mobile data, or uses the network if you
/// said so. Off by default. The Android side is the hobee_net plugin (packages/hobee_net).

enum NetType { wifi, cellular, ethernet, vpn, other, none }

/// What the phone is connected to right now. [ssid] and [bssid] (the router's hardware id) are null when
/// Android hides them (no location permission, or location turned off). [handle] is Android's id for this
/// connection; it stays the same until the phone leaves the network.
class NetInfo {
  final NetType type;
  final String? ssid, bssid;
  final int? handle;
  /// A VPN is connected (its traffic is tunneled whatever network is underneath).
  final bool vpn;
  const NetInfo(this.type, {this.ssid, this.bssid, this.handle, this.vpn = false});

  static NetInfo fromMap(Map<Object?, Object?>? m) {
    final t = NetType.values.asNameMap()[m?['type']] ?? NetType.none;
    return NetInfo(t, ssid: m?['ssid'] as String?, bssid: (m?['bssid'] as String?)?.toLowerCase(), handle: (m?['handle'] as num?)?.toInt(),
        vpn: m?['vpn'] == true || t == NetType.vpn);
  }

  /// Same connection as [o] (for "Use once" and change detection).
  bool same(NetInfo? o) => o != null && o.type == type && o.handle == handle && o.ssid == ssid && o.bssid == bssid;
}

/// A trusted Wi-Fi: its name plus one router's hardware id, so a look-alike network with the same name isn't trusted.
class TrustedNet {
  final String name, bssid;
  final String label;
  const TrustedNet(this.name, this.bssid, {this.label = ''});

  bool matches(NetInfo i) => i.type == NetType.wifi && i.ssid == name && i.bssid != null && i.bssid == bssid.toLowerCase();

  Map<String, String> toJson() => {'name': name, 'bssid': bssid, 'label': label};
  static TrustedNet? fromJson(Object? j) => j is Map && j['name'] is String && j['bssid'] is String
      ? TrustedNet(j['name'] as String, (j['bssid'] as String).toLowerCase(), label: j['label'] as String? ?? '')
      : null;
}

/// What to do on a Wi-Fi that isn't trusted.
enum UntrustedWifi { pause, mobileData, allow }

/// The decision for the network the phone is on.
enum NetDecision { allow, pause, mobileData }

class NetGuard {
  static const _ch = MethodChannel('hobee/net');

  static final enabled = ValueNotifier<bool>(false);
  static final untrusted = ValueNotifier<UntrustedWifi>(UntrustedWifi.pause);
  /// Mobile data allowed (directly, and as the way round an untrusted Wi-Fi).
  static final mobileData = ValueNotifier<bool>(true);
  static final trusted = ValueNotifier<List<TrustedNet>>(const []);
  /// Wi-Fi names you chose "Use mobile data" for: Hobees goes over mobile data there without asking again,
  /// until you trust or remove the network. Matched by name, as a work network has many routers (a look-alike
  /// only ever gets the safer choice).
  static final mobileNets = ValueNotifier<List<String>>(const []);
  /// A connected VPN (e.g. NordVPN, later SecuRDP) counts as safe on any network. On by default.
  static final vpnSafe = ValueNotifier<bool>(true);

  static final current = ValueNotifier<NetInfo?>(null);
  static final decision = ValueNotifier<NetDecision>(NetDecision.allow);
  /// True while Hobees' traffic really goes over mobile data (Android gave us the network).
  static final onMobileData = ValueNotifier<bool>(false);

  /// "Use once": this connection is allowed until the phone leaves it.
  static NetInfo? _once;
  /// Banner "Use mobile data": for this connection only (the saved setting stays as it is).
  static NetInfo? _mobileOnce;
  static SharedPreferences? _sp;

  /// Paused: Hobees must not go online. Checked before every web request, video and background run.
  static bool get paused => decision.value == NetDecision.pause || (decision.value == NetDecision.mobileData && !onMobileData.value);

  /// The rule, without side effects.
  static NetDecision decide({
    required bool on,
    required NetInfo? net,
    required List<TrustedNet> trustedNets,
    required UntrustedWifi onUntrusted,
    required bool mobileOk,
    bool vpnOk = true,
    NetInfo? once,
    NetInfo? mobileOnce,
    List<String> mobileNames = const [],
    bool hiddenOnTrusted = false,
  }) {
    if (!on || net == null) return NetDecision.allow;
    if (net.vpn && vpnOk) return NetDecision.allow; // tunneled: the network underneath only sees encrypted traffic
    switch (net.type) {
      case NetType.wifi:
        if (trustedNets.any((t) => t.matches(net))) return NetDecision.allow;
        // In the background Android hides the Wi-Fi name: the very connection last seen trusted stays allowed.
        if (hiddenOnTrusted && net.ssid == null) return NetDecision.allow;
        if (once != null && once.same(net)) return NetDecision.allow;
        if (mobileOnce != null && mobileOnce.same(net)) return mobileOk ? NetDecision.mobileData : NetDecision.pause;
        if (net.ssid != null && mobileNames.contains(net.ssid)) return mobileOk ? NetDecision.mobileData : NetDecision.pause;
        return switch (onUntrusted) {
          UntrustedWifi.allow => NetDecision.allow,
          UntrustedWifi.mobileData => mobileOk ? NetDecision.mobileData : NetDecision.pause,
          UntrustedWifi.pause => NetDecision.pause,
        };
      case NetType.cellular:
        return mobileOk ? NetDecision.allow : NetDecision.pause;
      case NetType.vpn: // a VPN on an unknown network, while 'A VPN counts as safe' is off
        return switch (onUntrusted) {
          UntrustedWifi.allow => NetDecision.allow,
          _ => NetDecision.pause,
        };
      case NetType.ethernet:
      case NetType.other:
      case NetType.none: // offline: nothing goes out anyway
        return NetDecision.allow;
    }
  }

  /// Background refresh, which may not read the Wi-Fi name: allowed only on the very connection last seen
  /// trusted while Hobees was open (same Android connection id), or on mobile data if allowed.
  static bool backgroundAllowed({required bool on, required NetInfo net, required int? trustedHandle, required bool mobileOk, bool vpnOk = true}) {
    if (!on) return true;
    if (net.vpn && vpnOk) return true;
    return switch (net.type) {
      NetType.wifi => trustedHandle != null && net.handle == trustedHandle,
      NetType.cellular => mobileOk,
      NetType.none || NetType.vpn => false,
      _ => true,
    };
  }

  /// A trusted network with this name exists, but not this router (another access point of a mesh, or a look-alike).
  static TrustedNet? sameNameOnly(NetInfo? i) {
    if (i == null || i.type != NetType.wifi || i.ssid == null) return null;
    if (trusted.value.any((t) => t.matches(i))) return null;
    for (final t in trusted.value) {
      if (t.name == i.ssid) return t;
    }
    return null;
  }

  static Future<void> load() async {
    final sp = _sp = await SharedPreferences.getInstance();
    enabled.value = sp.getBool('netSafety') ?? false;
    untrusted.value = UntrustedWifi.values.asNameMap()[sp.getString('netUntrusted')] ?? UntrustedWifi.pause;
    mobileData.value = sp.getBool('netMobileData') ?? true;
    vpnSafe.value = sp.getBool('netVpnSafe') ?? true;
    vpnSafe.addListener(() => sp.setBool('netVpnSafe', vpnSafe.value));
    try {
      trusted.value = [for (final j in jsonDecode(sp.getString('netTrusted') ?? '[]') as List) ?TrustedNet.fromJson(j)];
    } catch (_) {
      trusted.value = const [];
    }
    mobileNets.value = sp.getStringList('netMobileNets') ?? const [];
    mobileNets.addListener(() => sp.setStringList('netMobileNets', mobileNets.value));
    enabled.addListener(() => sp.setBool('netSafety', enabled.value));
    untrusted.addListener(() => sp.setString('netUntrusted', untrusted.value.name));
    mobileData.addListener(() => sp.setBool('netMobileData', mobileData.value));
    trusted.addListener(() => sp.setString('netTrusted', jsonEncode([for (final t in trusted.value) t.toJson()])));
    _wire();
    if (!_observing) {
      try {
        WidgetsBinding.instance.addObserver(_Resume());
        _observing = true;
      } catch (_) {} // no app binding (unit tests)
    }
    HttpOverrides.global = GuardedHttp();
    _ch.setMethodCallHandler((c) async {
      if (c.method == 'changed') _changedSoon();
    });
    try {
      await _ch.invokeMethod('watch');
    } catch (_) {}
    await refresh();
  }

  static bool _wired = false, _observing = false;

  /// Any settings change re-checks the network at once.
  static void _wire() {
    if (_wired) return;
    _wired = true;
    for (final n in [enabled, untrusted, mobileData, trusted, vpnSafe, mobileNets]) {
      n.addListener(() => unawaited(refresh()));
    }
  }

  static Timer? _debounce;
  static void _changedSoon() {
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 400), () => unawaited(refresh()));
  }

  static Future<NetInfo?> read() async {
    try {
      return NetInfo.fromMap(await _ch.invokeMapMethod<Object?, Object?>('current'));
    } catch (_) {
      return null;
    }
  }

  static Future<void>? _running;
  static bool _again = false;

  /// Re-reads the network and applies the decision (pause, mobile data or allow). One at a time: a change that
  /// arrives while one is running (e.g. while mobile data is being set up) runs right after it instead.
  static Future<void> refresh() {
    final r = _running;
    if (r != null) {
      _again = true;
      return r;
    }
    return _running = () async {
      try {
        do {
          _again = false;
          await _refresh();
        } while (_again);
      } catch (e) {
        debugPrint('net: $e');
      } finally {
        _running = null;
      }
    }();
  }

  /// Test seam: whether Hobees is on screen (Android only shows it the Wi-Fi name then).
  @visibleForTesting
  static bool Function() foreground = () {
    try {
      return const {null, AppLifecycleState.resumed}.contains(WidgetsBinding.instance.lifecycleState);
    } catch (_) {
      return true;
    }
  };

  static Future<void> _refresh() async {
    final net = await read();
    final hidden = !foreground() &&
        net != null &&
        net.type == NetType.wifi &&
        net.ssid == null &&
        net.handle != null &&
        net.handle == _sp?.getInt('netTrustedHandle');
    if (_once != null && !_once!.same(net)) _once = null; // left the network: "Use once" ends
    if (_mobileOnce != null && !_mobileOnce!.same(net)) _mobileOnce = null;
    // Android reports Wi-Fi signal changes every few seconds: only a different network counts.
    final old = current.value;
    final changed = old == null || net == null ? old != net : !(old.same(net) && old.vpn == net.vpn);
    if (changed) {
      current.value = net;
      debugPrint('net: ${net?.type.name} handle=${net?.handle} vpn=${net?.vpn} mobile=${onMobileData.value}');
    }
    final d = decide(
        on: enabled.value, net: net, trustedNets: trusted.value, onUntrusted: untrusted.value, mobileOk: mobileData.value, vpnOk: vpnSafe.value, once: _once, mobileOnce: _mobileOnce, mobileNames: mobileNets.value,
        hiddenOnTrusted: hidden);
    if (enabled.value && net != null && net.type == NetType.wifi && trusted.value.any((t) => t.matches(net))) {
      if (_sp?.getInt('netTrustedHandle') != (net.handle ?? -1)) await _sp?.setInt('netTrustedHandle', net.handle ?? -1); // for the background refresh (see [backgroundAllowed])
    }
    if (d == NetDecision.mobileData) {
      if (!onMobileData.value || decision.value != d) {
        decision.value = d;
        var ok = false;
        try {
          ok = await _ch.invokeMethod<bool>('bindCellular') ?? false;
        } catch (_) {}
        debugPrint('net: mobile data ${ok ? 'on' : 'not available'}');
        onMobileData.value = ok; // not available: stays paused (fail closed)
      }
    } else {
      if (onMobileData.value) {
        try {
          await _ch.invokeMethod('unbind');
        } catch (_) {}
        onMobileData.value = false;
      }
      decision.value = d;
    }
  }

  /// Banner "Use once": allow this connection until the phone leaves it.
  static Future<void> useOnce() async {
    _once = current.value;
    await refresh();
  }

  /// Banner "Use mobile data": route over mobile data on this Wi-Fi, and remember its name so it doesn't ask
  /// again (only for this connection when Android hides the name).
  static Future<void> mobileOnce() async {
    _mobileOnce = current.value;
    final name = current.value?.ssid;
    if (name != null && !mobileNets.value.contains(name)) mobileNets.value = [...mobileNets.value, name];
    await refresh();
  }

  /// Stop using mobile data on this Wi-Fi name (it asks again there).
  static void forgetMobile(String name) => mobileNets.value = [for (final x in mobileNets.value) if (x != name) x];

  /// Trust the Wi-Fi the phone is on (name + this router's id). False if Android hides them.
  static bool trustCurrent({String label = ''}) {
    final i = current.value;
    if (i == null || i.type != NetType.wifi || i.ssid == null || i.bssid == null) return false;
    if (mobileNets.value.contains(i.ssid)) forgetMobile(i.ssid!); // trusted now: no longer sent over mobile data
    if (trusted.value.any((t) => t.matches(i))) return true;
    trusted.value = [...trusted.value, TrustedNet(i.ssid!, i.bssid!, label: label)];
    return true;
  }

  static void forget(TrustedNet t) => trusted.value = [for (final x in trusted.value) if (!identical(x, t)) x];

  static void relabel(TrustedNet t, String label) =>
      trusted.value = [for (final x in trusted.value) identical(x, t) ? TrustedNet(x.name, x.bssid, label: label) : x];

  /// For the background isolate: may this run go online now? Null: yes; else the network it may not use.
  static Future<NetInfo?> backgroundRefused() async {
    final sp = await SharedPreferences.getInstance();
    if (!(sp.getBool('netSafety') ?? false)) return null;
    final net = await read() ?? const NetInfo(NetType.none);
    final ok = backgroundAllowed(on: true, net: net, trustedHandle: sp.getInt('netTrustedHandle'), mobileOk: sp.getBool('netMobileData') ?? true,
        vpnOk: sp.getBool('netVpnSafe') ?? true);
    return ok ? null : net;
  }

  /// Background isolate, on a Wi-Fi it can't recognise: from here on only this phone's own addresses (the SecuRDP
  /// link to your Redlib, encrypted) can be reached; every other request fails at once.
  static void tunnelOnly() {
    decision.value = NetDecision.pause;
    onMobileData.value = false;
    HttpOverrides.global = GuardedHttp();
  }

  @visibleForTesting
  static void debugReset() {
    _wire();
    enabled.value = false;
    untrusted.value = UntrustedWifi.pause;
    mobileData.value = true;
    vpnSafe.value = true;
    trusted.value = const [];
    mobileNets.value = const [];
    current.value = null;
    decision.value = NetDecision.allow;
    onMobileData.value = false;
    _once = null;
    _mobileOnce = null;
    _running = null; // a check left over from an earlier test must not hold up the next one
    _again = false;
  }
}

/// Thrown instead of loading while Wi-Fi safety has paused Hobees (the grid shows it with Retry).
class NetPausedException implements Exception {
  const NetPausedException();
  @override
  String toString() => 'Paused on an untrusted Wi-Fi. Use the banner at the top to continue.';
}

/// Every Dart web request (feeds, archive, images, downloads) goes through here. While Hobees is paused it is
/// sent to a closed local port, so it fails at once instead of quietly using an untrusted network. Requests to
/// this phone itself (a SecuRDP app link at 127.0.0.1) never touch the network, so they always go; requests to
/// your own Redlib instance also get the SecuRDP key, when one is set.
class GuardedHttp extends HttpOverrides {
  static const blockedProxy = 'PROXY 127.0.0.1:9';

  /// The proxy rule for one request (the gate itself).
  static String proxyFor(Uri u) =>
      NetGuard.paused && !(u.host == '127.0.0.1' || u.host == 'localhost') ? blockedProxy : 'DIRECT';

  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      KeyedHttpClient(super.createHttpClient(context)..findProxy = proxyFor);
}

/// An [HttpClient] that adds [RedlibConfig.headersFor] (the SecuRDP key) to requests for your own instance.
class KeyedHttpClient implements HttpClient {
  final HttpClient _c;
  KeyedHttpClient(this._c);

  Future<HttpClientRequest> _keyed(Future<HttpClientRequest> f) async {
    final r = await f;
    RedlibConfig.headersFor(r.uri).forEach(r.headers.set);
    return r;
  }

  @override
  Future<HttpClientRequest> open(String method, String host, int port, String path) => _keyed(_c.open(method, host, port, path));
  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) => _keyed(_c.openUrl(method, url));
  @override
  Future<HttpClientRequest> get(String host, int port, String path) => _keyed(_c.get(host, port, path));
  @override
  Future<HttpClientRequest> getUrl(Uri url) => _keyed(_c.getUrl(url));
  @override
  Future<HttpClientRequest> post(String host, int port, String path) => _keyed(_c.post(host, port, path));
  @override
  Future<HttpClientRequest> postUrl(Uri url) => _keyed(_c.postUrl(url));
  @override
  Future<HttpClientRequest> put(String host, int port, String path) => _keyed(_c.put(host, port, path));
  @override
  Future<HttpClientRequest> putUrl(Uri url) => _keyed(_c.putUrl(url));
  @override
  Future<HttpClientRequest> delete(String host, int port, String path) => _keyed(_c.delete(host, port, path));
  @override
  Future<HttpClientRequest> deleteUrl(Uri url) => _keyed(_c.deleteUrl(url));
  @override
  Future<HttpClientRequest> head(String host, int port, String path) => _keyed(_c.head(host, port, path));
  @override
  Future<HttpClientRequest> headUrl(Uri url) => _keyed(_c.headUrl(url));
  @override
  Future<HttpClientRequest> patch(String host, int port, String path) => _keyed(_c.patch(host, port, path));
  @override
  Future<HttpClientRequest> patchUrl(Uri url) => _keyed(_c.patchUrl(url));

  @override
  bool get autoUncompress => _c.autoUncompress;
  @override
  set autoUncompress(bool v) => _c.autoUncompress = v;
  @override
  Duration? get connectionTimeout => _c.connectionTimeout;
  @override
  set connectionTimeout(Duration? v) => _c.connectionTimeout = v;
  @override
  Duration get idleTimeout => _c.idleTimeout;
  @override
  set idleTimeout(Duration v) => _c.idleTimeout = v;
  @override
  int? get maxConnectionsPerHost => _c.maxConnectionsPerHost;
  @override
  set maxConnectionsPerHost(int? v) => _c.maxConnectionsPerHost = v;
  @override
  String? get userAgent => _c.userAgent;
  @override
  set userAgent(String? v) => _c.userAgent = v;
  @override
  void addCredentials(Uri url, String realm, HttpClientCredentials credentials) => _c.addCredentials(url, realm, credentials);
  @override
  void addProxyCredentials(String host, int port, String realm, HttpClientCredentials credentials) =>
      _c.addProxyCredentials(host, port, realm, credentials);
  @override
  set authenticate(Future<bool> Function(Uri url, String scheme, String? realm)? f) => _c.authenticate = f;
  @override
  set authenticateProxy(Future<bool> Function(String host, int port, String scheme, String? realm)? f) => _c.authenticateProxy = f;
  @override
  set badCertificateCallback(bool Function(X509Certificate cert, String host, int port)? callback) =>
      _c.badCertificateCallback = callback;
  @override
  set connectionFactory(Future<ConnectionTask<Socket>> Function(Uri url, String? proxyHost, int? proxyPort)? f) =>
      _c.connectionFactory = f;
  @override
  set findProxy(String Function(Uri url)? f) => _c.findProxy = f;
  @override
  set keyLog(Function(String line)? callback) => _c.keyLog = callback;
  @override
  void close({bool force = false}) => _c.close(force: force);
}

/// Back on screen: check the network again. A check made in the background couldn't see the Wi-Fi name, and
/// nothing else would re-check until the network changed.
class _Resume with WidgetsBindingObserver {
  @override
  void didChangeAppLifecycleState(AppLifecycleState s) {
    if (s == AppLifecycleState.resumed) unawaited(NetGuard.refresh());
  }
}
