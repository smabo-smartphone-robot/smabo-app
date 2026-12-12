import 'dart:io';

import 'package:flutter/services.dart' show rootBundle;
import 'package:smabo_hub/smabo_hub.dart';

import '../core/models/app_settings.dart';

/// The smabo hub running inside the app (packages/smabo_hub).
///
/// The ESP32 and browsers connect to `ws://<phone>:9090/`; the app itself
/// connects to it over 127.0.0.1 like any other client. It also serves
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

  /// Whether the hub works out `/odom` from the ESP32's `/wheel_vel`.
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
