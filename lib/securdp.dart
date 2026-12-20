import 'package:flutter/services.dart';
import 'public_sources.dart' show RedlibConfig;

/// SecuRDP app links: Hobees reaches your own Redlib through a link SecuRDP opens on this phone
/// (`http://127.0.0.1:<port>`), carried over SSH to your hub. A link set to "Only apps I allow" needs a key,
/// which SecuRDP hands out once (it asks you first); Hobees then sends it on each request to that link.
class SecuRdp {
  static const _ch = MethodChannel('hobee/securdp');

  /// The app link's name on the hub, as set up in SecuRDP.
  static const link = 'redlib';

  /// Asks SecuRDP for the key of the link at your instance's port and saves it. Returns null when saved,
  /// otherwise why not.
  static Future<String?> requestKey() async {
    final u = Uri.tryParse(RedlibConfig.preferred.value);
    if (!RedlibConfig.own || u == null) return 'Set your own instance (http://127.0.0.1:<port>) first';
    try {
      final r = await _ch.invokeMapMethod<String, String>('requestKey', {'link': link, 'port': u.port});
      final key = r?['key'];
      if (key == null || key.isEmpty) return r?['error'] ?? 'SecuRDP gave no key';
      RedlibConfig.key.value = key;
      await RedlibConfig.save();
      return null;
    } on PlatformException catch (e) {
      return e.message ?? 'SecuRDP could not be asked';
    } on MissingPluginException {
      return 'Not available on this device';
    }
  }

  static Future<void> clearKey() async {
    RedlibConfig.key.value = null;
    await RedlibConfig.save();
  }
}
