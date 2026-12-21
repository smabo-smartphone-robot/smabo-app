import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart' show rootBundle;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:smabo_hub/smabo_hub.dart';

import '../core/models/app_settings.dart';

/// The smabo hub running inside the app (packages/smabo_hub).
///
/// The ESP32 and browsers connect to `ws://<phone>:9090/esp32` and
/// `ws://<phone>:9090/web`; the app itself connects to `/app` over 127.0.0.1
/// like any other client. It also serves
/// smabo-web (assets/web/smabo-web.zip, see tools/fetch_web.sh) on the same
/// port, so a browser only needs `http://<phone>:9090/`.
class HubService {
  HubService({void Function(String)? log, this.onChange}) : _log = log ?? ((_) {});
  final void Function(String) _log;

  /// Called when a client joins or leaves.
  final void Function()? onChange;

  Hub? _hub;
  MdnsResponder? _mdns;

  /// The name browsers and the ESP32 can use instead of the address.
  static const mdnsName = 'smabo-app';
  String? error;
  bool webBundled = false;

  bool get running => _hub != null;

  /// Called when smabo-web changes the LLM or speech recognition settings (the
  /// mic follows [speechSource]).
  void Function()? onSettingsChanged;
  final List<StreamSubscription<void>> _settingsSubs = [];

  /// Where speech becomes text (phone, api, extension: the hub's `speechSources`).
  String get speechSource => _hub?.speech.config.source ?? 'phone';

  /// Whether the LLM answers what the phone hears.
  bool get llmEnabled => _hub?.llm.config.enabled ?? false;

  /// Turn the LLM on or off; why it could not be (e.g. `no address`: it is
  /// not set yet), or null.
  Future<String?> setLlmEnabled(bool on) async =>
      await (_hub?.llm.change({'enabled': on}) ?? Future.value('no hub'));

  /// How many clients of a role are connected: web (browsers), app (this
  /// app's own connection), esp32, ext (a program outside the phone).
  int count(String role) => _hub?.count(role) ?? 0;

  /// The REST address the device of [role] (esp32, app) announced, or null.
  String? deviceUrl(String role) => _hub?.deviceUrl(role);

  /// The last REST request smabo-web made to the device of [role] through
  /// the hub: when, and whether the device answered.
  (DateTime, bool)? restLast(String role) => _hub?.restLast[role];

  /// Topics not handed to an extension (what is not sent outside).
  Set<String> _withheld = {};
  set extWithheld(Set<String> topics) {
    _withheld = topics;
    _hub?.extWithheld = topics;
  }

  /// Whether the hub works out `/odom` from the ESP32's `/wheel_vels`.
  bool _odom = true;
  set odomEnabled(bool on) {
    _odom = on;
    _hub?.odomEnabled = on;
  }

  Future<void> start() async {
    if (_hub != null) return;
    WebFiles? web;
    try {
      final zip = await rootBundle.load('assets/web/smabo-web.zip');
      web = WebFiles.zip(zip.buffer.asUint8List(zip.offsetInBytes, zip.lengthInBytes));
    } catch (_) {
      // built without tools/fetch_web.sh: the WebSocket still works
    }
    webBundled = web != null;
    final hub = Hub(web: web, inApp: true, log: (m) => _log('hub: $m'))..onClientsChanged = onChange;
    // the LLM, speech recognition and connection settings (smabo-web's Config tab) are kept with the app's
    await hub.llm.useStore(PrefsLlmConfigStore(log: _log));
    for (final changes in [hub.llm.changes, hub.speech.changes]) {
      _settingsSubs.add(changes.listen((_) => onSettingsChanged?.call()));
    }
    try {
      await hub.start(address: InternetAddress.anyIPv4.address, port: AppSettings.hubPort);
      _hub = hub
        ..extWithheld = _withheld
        ..odomEnabled = _odom;
      error = null;
      _log('hub: listening on :${AppSettings.hubPort}${webBundled ? ' (with smabo-web)' : ''}');
      final m = MdnsResponder(mdnsName, log: _log);
      try {
        await m.start();
        _mdns = m;
      } catch (e) {
        _log('mdns: could not start: $e');
      }
    } catch (e) {
      error = '$e';
      _log('hub: could not start: $e');
    }
  }

  Future<void> stop() async {
    _mdns?.stop();
    _mdns = null;
    for (final s in _settingsSubs) {
      await s.cancel();
    }
    _settingsSubs.clear();
    await _hub?.stop();
    _hub = null;
  }

  /// This phone's LAN addresses (for "open http://<address>:9090/").
  static Future<List<String>> addresses() async {
    final out = <String>[];
    for (final i in await NetworkInterface.list(type: InternetAddressType.IPv4)) {
      for (final a in i.addresses) {
        if (!a.isLoopback) out.add(a.address);
      }
    }
    return out;
  }
}

/// Where the keys are kept: the OS's own encrypted store.
abstract class SecretStore {
  Future<String?> read(String key);

  /// An empty [value] removes it.
  Future<void> write(String key, String value);
}

/// Android: encrypted with a key held by the Keystore. iOS: the Keychain
/// (readable after the first unlock, on this device only).
class DeviceSecretStore implements SecretStore {
  static const _s = FlutterSecureStorage(
    iOptions: IOSOptions(accessibility: KeychainAccessibility.first_unlock_this_device),
  );

  @override
  Future<String?> read(String key) => _s.read(key: key);

  @override
  Future<void> write(String key, String value) =>
      value.isEmpty ? _s.delete(key: key) : _s.write(key: key, value: value);
}

/// The hub's settings (LLM, speech recognition, tools): the API keys in [secrets], the rest in the app's
/// preferences (one JSON string). Keys an earlier version left in the
/// preferences are moved over when read.
class PrefsLlmConfigStore implements LlmConfigStore {
  PrefsLlmConfigStore({SecretStore? secrets, void Function(String)? log})
      : secrets = secrets ?? DeviceSecretStore(),
        _log = log ?? ((_) {});
  final SecretStore secrets;
  final void Function(String) _log;

  static const key = 'smabo.llmConfig';
  static const secretFields = ['api_key', 'stt_api_key'];
  static String secretKey(String field) => '$key.$field';

  /// Keys that could not be read: an empty one is then not saved over them.
  final _unread = <String>{};

  @override
  Future<Map<String, dynamic>?> load() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(key);
    if (raw == null || raw.isEmpty) return null;
    final decoded = jsonDecode(raw);
    if (decoded is! Map) return null;
    final j = decoded.cast<String, dynamic>();
    var moved = false;
    for (final f in secretFields) {
      final old = j[f];
      try {
        if (old is String && old.isNotEmpty) {
          await secrets.write(secretKey(f), old);
          if (await secrets.read(secretKey(f)) != old) throw StateError('it did not read back');
          moved = true;
        } else {
          j[f] = await secrets.read(secretKey(f)) ?? '';
        }
      } catch (e) {
        // Not moved: it stays where it was and is tried again next time
        _unread.add(f);
        _log('llm: the secure storage failed for $f (${e.runtimeType})');
        if (old is! String) j.remove(f);
      }
    }
    if (moved) {
      await prefs.setString(key, jsonEncode({
        for (final e in j.entries)
          if (!secretFields.contains(e.key) || _unread.contains(e.key)) e.key: e.value
      }));
      _log('llm: moved the API keys to the secure storage');
    }
    return j;
  }

  @override
  Future<void> save(Map<String, dynamic> json) async {
    final prefs = await SharedPreferences.getInstance();
    // The rest first: a failing secure storage must not lose it. Keys never go there.
    await prefs.setString(key, jsonEncode({
      for (final e in json.entries)
        if (!secretFields.contains(e.key)) e.key: e.value
    }));
    for (final f in secretFields) {
      final v = json[f];
      if (v is! String || (v.isEmpty && _unread.contains(f))) continue;
      await secrets.write(secretKey(f), v);
      _unread.remove(f);
    }
  }
}
