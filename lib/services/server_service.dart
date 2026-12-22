import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart' show rootBundle;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:smabo_server/smabo_server.dart';

import '../core/models/app_settings.dart';

/// The smabo server running inside the app (packages/smabo_server).
///
/// smabo-mcu, browsers and other programs connect to `ws://<phone>:9090`; the
/// app itself does so over 127.0.0.1, like any other client. It also serves
/// smabo-web (assets/web/smabo-web.zip, see tools/fetch_web.sh) on the same
/// port, so a browser only needs `http://<phone>:9090/`.
class ServerService {
  ServerService({void Function(String)? log, this.onChange}) : _log = log ?? ((_) {});
  final void Function(String) _log;

  /// Called when a client joins or leaves.
  final void Function()? onChange;

  Server? _server;
  MdnsResponder? _mdns;

  /// The name browsers and smabo-mcu can use instead of the address.
  static const mdnsName = 'smabo-app';
  String? error;
  bool webBundled = false;

  bool get running => _server != null;

  /// Called when smabo-web changes the LLM or speech recognition settings (the
  /// mic follows [speechSource]).
  void Function()? onSettingsChanged;
  final List<StreamSubscription<void>> _settingsSubs = [];

  /// Where speech becomes text (phone, api, extension: the server's `speechSources`).
  String get speechSource => _server?.speech.config.source ?? 'phone';

  /// Whether the LLM answers what the phone hears.
  bool get llmEnabled => _server?.llm.config.enabled ?? false;

  /// Turn the LLM on or off; why it could not be (e.g. `no address`: it is
  /// not set yet), or null.
  Future<String?> setLlmEnabled(bool on) async =>
      await (_server?.llm.change({'enabled': on}) ?? Future.value('no server'));

  /// Who is connected (this app's own connection too).
  List<ClientInfo> get clients => _server?.clients ?? const [];

  /// The last REST request smabo-web made through the server to the device called
  /// [name]: when, and whether the device answered.
  (DateTime, bool)? restLast(String name) => _server?.restLast[name];

  /// Topics handed only to the operating screens (what is not sent outside).
  Set<String> _withheld = {};
  set withheld(Set<String> topics) {
    _withheld = topics;
    _server?.withheld = topics;
  }

  /// Whether the server works out `/odom` from smabo-mcu's `/wheel_vels`.
  bool _odom = true;
  set odomEnabled(bool on) {
    _odom = on;
    _server?.odomEnabled = on;
  }

  Future<void> start() async {
    if (_server != null) return;
    WebFiles? web;
    try {
      final zip = await rootBundle.load('assets/web/smabo-web.zip');
      web = WebFiles.zip(zip.buffer.asUint8List(zip.offsetInBytes, zip.lengthInBytes));
    } catch (_) {
      // built without tools/fetch_web.sh: the WebSocket still works
    }
    webBundled = web != null;
    final server = Server(web: web, inApp: true, log: (m) => _log('server: $m'))..onClientsChanged = onChange;
    // the LLM, speech recognition and connection settings (smabo-web's Config tab) are kept with the app's
    await server.llm.useStore(PrefsLlmConfigStore(log: _log));
    for (final changes in [server.llm.changes, server.speech.changes]) {
      _settingsSubs.add(changes.listen((_) => onSettingsChanged?.call()));
    }
    try {
      await server.start(address: InternetAddress.anyIPv4.address, port: AppSettings.serverPort);
      _server = server
        ..withheld = _withheld
        ..odomEnabled = _odom;
      error = null;
      _log('server: listening on :${AppSettings.serverPort}${webBundled ? ' (with smabo-web)' : ''}');
      final m = MdnsResponder(mdnsName, log: _log);
      try {
        await m.start();
        _mdns = m;
      } catch (e) {
        _log('mdns: could not start: $e');
      }
    } catch (e) {
      error = '$e';
      _log('server: could not start: $e');
    }
  }

  Future<void> stop() async {
    _mdns?.stop();
    _mdns = null;
    for (final s in _settingsSubs) {
      await s.cancel();
    }
    _settingsSubs.clear();
    await _server?.stop();
    _server = null;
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

/// The server's settings (LLM, speech recognition, tools): the API keys in [secrets], the rest in the app's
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
