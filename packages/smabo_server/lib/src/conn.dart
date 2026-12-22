/// One open WebSocket. What it may do does not depend on who it is: the name
/// it gives in `/hello` is only shown.
library;

import 'dart:io';

import 'frames.dart' as frames;
import 'protocol.g.dart';

class Conn {
  Conn(this.ws, String remote) : remote = remote.startsWith('::ffff:') ? remote.substring(7) : remote;
  final WebSocket ws;

  /// The peer's address as the server sees it (an IPv4-mapped IPv6 address is shown as IPv4).
  final String remote;

  /// When it connected (UNIX seconds).
  final int since = DateTime.now().millisecondsSinceEpoch ~/ 1000;

  // ── what it said in /hello ──────────────────────────────────────────────
  String? _name;
  String version = '';
  int protocol = 0;

  /// The port of its REST API; 0: it has none.
  int httpPort = 0;

  /// What to call it: its name, or its address when it did not say.
  String get name => _name ?? remote;

  /// The program behind it, the same after it connects again (when it said who it is).
  Object get program => _name == null ? this : (remote, _name);

  bool get speaksOurs => protocol == ServerTables.version;

  void onHello(Map msg) {
    _name = frames.textOf(msg, 'client');
    version = frames.textOf(msg, 'version') ?? '';
    protocol = msg['protocol'] is int ? msg['protocol'] as int : 0;
    final port = msg['http_port'];
    httpPort = port is int && port > 0 && port < 65536 ? port : 0;
  }

  /// Its REST API, on the machine it connects from; null when it has none.
  String? get url => httpPort == 0 || !open ? null : 'http://${remote.contains(':') ? '[$remote]' : remote}:$httpPort';

  // ── topics ──────────────────────────────────────────────────────────────
  /// Topics it asked for, and those it said it sends (`advertise`).
  final Set<String> subs = {}, adverts = {};

  /// Topics it has sent, and those that were refused (logged once each).
  final Set<String> sent = {}, refused = {};
  static const _maxSent = 200;

  /// Notes that it sent [topic]; true the first time.
  bool noteSent(String topic) => sent.length < _maxSent && sent.add(topic);

  /// Whether it sends [topic], or said it will.
  bool sends(String topic) => sent.contains(topic) || adverts.contains(topic);

  bool get open => ws.readyState == WebSocket.open;

  void send(String text) {
    if (!open) return;
    try {
      ws.add(text);
    } catch (_) {}
  }
}
