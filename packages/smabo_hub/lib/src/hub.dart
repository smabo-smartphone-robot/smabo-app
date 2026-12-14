/// The smabo hub: the one WebSocket server everything connects to.
///
/// It speaks a rosbridge v2.0 subset:
///
///   1. connect to `ws://<hub>:9090/` (no pairing: anyone on the LAN may connect)
///   2. advertise / subscribe, then publish with the source prefix
///      (`/web`, `/app`, `/esp32`, `/ext`); the hub strips it and delivers the
///      canonical topic by role (below)
///   3. `/hello` once; the hub answers on `/server/info`
///
/// Routing:
///   web   → /cmd_vel, /servo/command (one browser at a time, control.dart) and
///           /ping → esp32; /expression, /look_at, /speech/say and the camera
///           preview signalling (/webrtc/preview, web_answer, web_ice) and
///           /vision/config → app; a topic not in web's table is dropped (the
///           Nav tab sends its commands to smabo-ros's rosbridge on the PC)
///   app   → /cmd_vel, /servo/command (image-processing tracking) → esp32;
///           /webrtc/offer, /webrtc/app_ice, /speech/audio → ext; the rest → web
///           (and to ext when it reads the topic)
///   esp32 → /wheel_vel is integrated into /odom (unless [Hub.odomEnabled] is off);
///           everything → web (and ext);
///           /config and /joint_states also → app (the tracking needs the joints)
///   ext   → /cmd_vel, /servo/command → esp32 (not held by the browsers'
///           control); /expression, /look_at, /speech/say and /webrtc/answer
///           → app; the rest → web
///
/// Commands with a result (protocol.json `commands`): a command
/// (`/speech/say` …, from web or ext) goes to its handler (app), which
/// answers on the result topic with the same id; the result reaches web and ext.
/// Commands web and app send (HubTables.observe) are also copied to ext as
/// `/observed/web/cmd_vel` …, so a ROS 2 program can see everything.
///
/// Image processing runs in smabo-app. `ext` is smabo-ros's smabo_ros_bridge
/// connecting as a client for what needs ROS 2 (Nav2, MoveIt 2). Without it
/// the robot still drives, talks, sees and streams its camera.
///
/// HTTP on the same port: the device relay (gateway.dart) and, when [Hub.web]
/// is set, smabo-web's built files.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'control.dart';
import 'frames.dart' as frames;
import 'gateway.dart';
import 'hello.dart';
import 'odometry.dart';
import 'protocol.g.dart';

const hubName = 'smabo-hub';

/// rosbridge bookkeeping ops: the hub delivers by role, not by subscription,
/// so these only serve to recognise the role.
const housekeepingOps = {'advertise', 'unadvertise', 'subscribe', 'unsubscribe'};

const roles = ['web', 'app', 'esp32', 'ext'];

// Topics a device publishes to say where its REST API is (kept for the relay)
const _urlTopics = {'esp32': '/config_url', 'app': '/phone/config_url'};
const _webToApp = {'/webrtc/preview', '/webrtc/web_answer', '/webrtc/web_ice', '/vision/config'};
const _esp32ToApp = {'/config', '/joint_states'};
const _appToExt = {'/webrtc/offer', '/webrtc/app_ice', '/speech/audio'};
const _extToApp = {'/webrtc/answer'};

/// Remove a source prefix (e.g. `/web`) from a topic.
String stripPrefix(String topic, String prefix) =>
    topic.startsWith('$prefix/') ? topic.substring(prefix.length) : topic;

/// The role whose source prefix [topic] carries, or null.
String? roleOfTopic(String topic) {
  for (final e in HubTables.prefixes.entries) {
    if (topic.startsWith('${e.value}/')) return e.key;
  }
  return null;
}

final Map<String, String> _subscribeRole = () {
  final owners = <String, Set<String>>{};
  HubTables.subscribe.forEach((role, topics) {
    for (final t in topics) {
      owners.putIfAbsent(t, () => {}).add(role);
    }
  });
  return {
    for (final e in owners.entries)
      if (e.value.length == 1) e.key: e.value.first
  };
}();

/// The role a frame reveals (a prefixed publish/advertise, or a subscribe to
/// a topic only one role reads), or null.
String? roleOfFrame(Map<String, dynamic> frame) {
  final topic = frame['topic'];
  if (topic is! String) return null;
  final op = frame['op'];
  if (op == 'publish' || op == 'advertise') return roleOfTopic(topic);
  if (op == 'subscribe') return _subscribeRole[topic];
  return null;
}

/// One open WebSocket.
class Conn {
  Conn(this.ws, String remote) : remote = remote.startsWith('::ffff:') ? remote.substring(7) : remote;
  final WebSocket ws;

  /// The peer's address as the hub sees it (an IPv4-mapped IPv6 address is shown as IPv4).
  final String remote;

  /// When it connected (UNIX seconds).
  final int since = DateTime.now().millisecondsSinceEpoch ~/ 1000;
  String? role;
  Hello? hello;
  String name = '';
  final Set<String> previewPeers = {};

  void send(String text) {
    if (ws.readyState != WebSocket.open) return;
    try {
      ws.add(text);
    } catch (_) {}
  }
}

class Hub {
  /// [web]: serve smabo-web's built files on plain GET requests.
  Hub({this.web, this.version = '0.3.0', this.inApp = false, void Function(String)? log})
      : log = log ?? ((m) => stderr.writeln('[hub] $m'));

  final WebFiles? web;
  final String version;

  /// Running inside smabo-app (not the CLI on a PC): browsers then treat
  /// the hub and the app as one.
  final bool inApp;
  final void Function(String) log;

  /// Called after a client joins or leaves (e.g. to show who is connected).
  void Function()? onClientsChanged;

  HttpServer? _server;
  final Map<String, Set<Conn>> _byRole = {for (final r in roles) r: {}};
  final control = Control();
  final odom = Odometry();

  /// Off: `/wheel_vel` is passed on as it is and no `/odom` is made (a
  /// program outside may integrate it itself).
  bool odomEnabled = true;
  int _webCount = 0;
  // Where each device's REST API is: role → (url, connection that announced it)
  final Map<String, (String, Conn)> _deviceUrls = {};
  // The app's image-processing settings, for browsers that join later
  String? _visionConfigFrame;
  late final Gateway _gateway = Gateway(this);

  /// The last REST request relayed to each device (app, esp32): when, and
  /// whether the device answered. Only browsers (smabo-web) send them.
  final Map<String, (DateTime, bool)> restLast = {};

  /// A REST request to the device of [role] was relayed ([ok]: it answered).
  void restRelayed(String role, bool ok) {
    restLast[role] = (DateTime.now(), ok);
    onClientsChanged?.call();
  }

  int get port => _server?.port ?? 0;
  int count(String role) => _byRole[role]!.length;
  bool get extConnected => count('ext') > 0;

  Future<void> start({Object address = '0.0.0.0', int port = 9090}) async {
    _server = await HttpServer.bind(address, port, shared: true);
    _server!.listen(_onRequest);
    log('listening on ws://${_server!.address.address}:${_server!.port}/');
  }

  Future<void> stop() async {
    for (final set in _byRole.values) {
      for (final c in set.toList()) {
        await c.ws.close();
      }
    }
    await _server?.close(force: true);
    _server = null;
    _gateway.close();
  }

  // ── HTTP ────────────────────────────────────────────────────────────────
  Future<void> _onRequest(HttpRequest req) async {
    try {
      if (req.uri.path == '/' && WebSocketTransformer.isUpgradeRequest(req)) {
        final ws = await WebSocketTransformer.upgrade(req);
        ws.pingInterval = const Duration(seconds: 5);
        final remote = req.connectionInfo?.remoteAddress.address ?? '?';
        unawaited(_handleWs(Conn(ws, remote)));
        return;
      }
      if (await _gateway.handle(req)) return;
      if (web != null && (req.method == 'GET' || req.method == 'HEAD')) {
        await serveStatic(req, web!);
        return;
      }
      req.response.statusCode = HttpStatus.notFound;
      await req.response.close();
    } catch (e) {
      log('request ${req.method} ${req.uri.path} failed: $e');
      try {
        req.response.statusCode = HttpStatus.internalServerError;
        await req.response.close();
      } catch (_) {}
    }
  }

  // ── WebSocket ───────────────────────────────────────────────────────────
  Future<void> _handleWs(Conn c) async {
    final frames0 = StreamIterator(c.ws);
    try {
      while (await frames0.moveNext()) {
        final data = frames0.current;
        if (data is! String) continue;
        Object? decoded;
        try {
          decoded = jsonDecode(data);
        } on FormatException {
          continue;
        }
        if (decoded is! Map) continue;
        final frame = decoded.cast<String, dynamic>();
        final op = frame['op'];
        if (c.role == null) {
          // frames before the role is known (e.g. a rosbridge client's call_service) are dropped
          final role = roleOfFrame(frame);
          if (role == null) continue;
          c.role = role;
          _join(c);
        }
        if (housekeepingOps.contains(op)) continue;
        if (op == 'control') {
          if (c.role == 'web') _onControl(c, frame);
          continue;
        }
        _dispatch(c, frame);
      }
    } catch (e) {
      log('connection from ${c.remote} failed: $e');
    } finally {
      if (c.role != null) _leave(c);
      await frames0.cancel();
    }
  }

  // ── joining and leaving ─────────────────────────────────────────────────
  String _infoFrame() => frames.pub('/server/info', {
        'data': jsonEncode({
          'protocol': HubTables.version,
          'server': hubName,
          'version': version,
          'ext': extConnected,
          // the outside programs: where they connect from, what they said in /hello
          'exts': [
            for (final c in _byRole['ext']!)
              {
                'addr': c.remote,
                'client': c.hello?.client,
                'version': c.hello?.version,
                'since': c.since,
              }
          ],
          'in_app': inApp,
        })
      });

  void _sendRole(String role, String text) {
    for (final c in _byRole[role]!.toList()) {
      c.send(text);
    }
  }

  void _notifyWeb(String role, String event) => _sendRole('web', frames.notice(role, event, count(role)));

  void _join(Conn c) {
    final role = c.role!;
    _byRole[role]!.add(c);
    log('$role connected from ${c.remote} (total=${count(role)})');
    onClientsChanged?.call();
    if (role != 'web') {
      c.send(_infoFrame());
      _notifyWeb(role, 'connected');
      if (role == 'ext') {
        // ext: true, to the browsers and to smabo-app (it sends the audio and
        // video outside only while something is there)
        _sendRole('web', _infoFrame());
        _sendRole('app', _infoFrame());
      }
      return;
    }
    _webCount++;
    c.name = 'browser $_webCount';
    if (_visionConfigFrame != null) c.send(_visionConfigFrame!);
    c.send(_infoFrame());
    c.send(control.notice(c));
    for (final r in ['app', 'esp32', 'ext']) {
      if (count(r) > 0) c.send(frames.notice(r, 'connected', count(r)));
    }
    for (final r in ['app', 'esp32', 'ext']) {
      for (final o in _byRole[r]!) {
        if (o.hello != null) c.send(o.hello!.notice(r));
      }
    }
  }

  void _leave(Conn c) {
    final role = c.role!;
    _byRole[role]!.remove(c);
    log('$role disconnected (total=${count(role)})');
    onClientsChanged?.call();
    final url = _deviceUrls[role];
    if (url != null && identical(url.$2, c)) _deviceUrls.remove(role);
    if (role == 'web') {
      // the camera stops sending to a closed browser
      for (final peer in c.previewPeers) {
        _sendRole('app', frames.pub('/webrtc/preview', {'data': jsonEncode({'on': false, 'peer': peer})}));
      }
      if (control.release(c)) _controlChanged();
      return;
    }
    _notifyWeb(role, 'disconnected');
    if (role == 'app' && count('app') == 0) _visionConfigFrame = null;
    if (role == 'ext') {
      _sendRole('web', _infoFrame()); // the list of outside programs
      if (!extConnected) _sendRole('app', _infoFrame());
    }
  }

  /// REST base URL of the connected device of [role], or null.
  String? deviceUrl(String role) {
    final e = _deviceUrls[role];
    if (e == null || e.$2.ws.readyState != WebSocket.open) return null;
    return e.$1;
  }

  // ── dispatch ────────────────────────────────────────────────────────────
  void _dispatch(Conn c, Map<String, dynamic> frame) {
    final role = c.role!;
    if (frame['op'] != 'publish') {
      // an ESP32's notice etc. is shown to the browsers
      if (role != 'web') _sendRole('web', jsonEncode(frame));
      return;
    }
    final topic = frame['topic'];
    if (topic is! String) return;
    final prefix = HubTables.prefixes[role]!;
    final t = stripPrefix(topic, prefix);
    frame['topic'] = t;
    if (t == _urlTopics[role]) {
      final msg = frame['msg'];
      final url = msg is Map ? msg['data'] : null;
      if (url is String && (url.startsWith('http://') || url.startsWith('https://'))) {
        _deviceUrls[role] = (url, c);
      }
    }
    if (t == '/hello') {
      _onHello(c, frame);
      return;
    }
    switch (role) {
      case 'web':
        _fromWeb(c, t, frame);
      case 'app':
        _fromApp(t, frame);
      case 'esp32':
        _fromEsp32(t, frame);
      case 'ext':
        _fromExt(t, frame);
    }
  }

  void _onHello(Conn c, Map<String, dynamic> frame) {
    final h = Hello.parse(frame);
    c.hello = h;
    if (h.compatible) {
      log('${c.role} hello: ${h.client} ${h.version} (protocol ${h.protocol})');
    } else {
      log('${c.role} (${h.client} ${h.version}) speaks protocol ${h.protocol}; '
          'the hub speaks ${HubTables.version}, so some features may not work');
    }
    c.send(_infoFrame());
    if (c.role == 'ext') _sendRole('web', _infoFrame()); // its name in the list
    if (c.role != 'web') _sendRole('web', h.notice(c.role!));
  }

  /// Topics not handed to ext even though it reads them: what the phone's
  /// user chose not to send outside (e.g. `/speech/recognized`).
  Set<String> extWithheld = {};

  /// To ext as well, when it reads [topic] (and it is not withheld).
  void _alsoExt(String topic, String text) {
    if (HubTables.subscribe['ext']!.contains(topic) && !extWithheld.contains(topic)) {
      _sendRole('ext', text);
    }
  }

  /// A copy of a command [role] sent, to ext as `/observed/<role prefix><topic>`
  /// (read only: the bridge shows it in ROS without obeying it).
  void _observe(String role, String topic, Map<String, dynamic> frame) {
    if (!HubTables.observe.contains(topic) || _byRole['ext']!.isEmpty) return;
    final copy = {...frame, 'topic': '${HubTables.observedPrefix}${HubTables.prefixes[role]}$topic'};
    _sendRole('ext', jsonEncode(copy));
  }

  void _fromWeb(Conn c, String topic, Map<String, dynamic> frame) {
    if (!HubTables.publish['web']!.contains(topic)) return;
    if (controlTopics.contains(topic) && !isStop(frame)) {
      final (allowed, changed) = control.allow(c, c.name);
      if (changed) _controlChanged(stop: false); // nobody was driving
      if (!allowed) return; // another browser drives
    }
    _observe('web', topic, frame);
    final text = jsonEncode(frame);
    if (_webToApp.contains(topic)) {
      if (topic == '/webrtc/preview') {
        final d = frames.dataJson(frame);
        final peer = d['peer'];
        if (peer is String) {
          d['on'] == true ? c.previewPeers.add(peer) : c.previewPeers.remove(peer);
        }
      }
      _sendRole('app', text);
    } else if (HubTables.appTopics.contains(topic)) {
      _sendRole('app', text);
    } else {
      _sendRole('esp32', text);
    }
  }

  void _fromApp(String topic, Map<String, dynamic> frame) {
    final text = jsonEncode(frame);
    if (_appToExt.contains(topic)) {
      _sendRole('ext', text);
      return;
    }
    if (controlTopics.contains(topic)) {
      // tracking a face or a marker: like smabo-app's vision, not held by
      // the browsers' control
      _sendRole('esp32', text);
      _observe('app', topic, frame);
      return;
    }
    if (topic == '/vision/config') _visionConfigFrame = text;
    _sendRole('web', text);
    _alsoExt(topic, text);
  }

  void _fromEsp32(String topic, Map<String, dynamic> frame) {
    final text = jsonEncode(frame);
    final msg = frame['msg'] is Map ? frame['msg'] as Map : const {};
    if (topic == '/wheel_vel' && odomEnabled) {
      double n(Object? v) => v is num ? v.toDouble() : 0.0;
      final r = odom.integrate(n(msg['left']), n(msg['right']), n(msg['dt']));
      if (r != null) {
        final o = frames.odom(r);
        _sendRole('web', o);
        _alsoExt('/odom', o);
      }
    } else if (topic == '/config') {
      final cfg = frames.dataJson(frame);
      if (cfg.isNotEmpty) odom.updateConfig(cfg);
    }
    _sendRole('web', text);
    if (_esp32ToApp.contains(topic)) _sendRole('app', text);
    _alsoExt(topic, text);
  }

  void _fromExt(String topic, Map<String, dynamic> frame) {
    final text = jsonEncode(frame);
    if (controlTopics.contains(topic)) {
      _sendRole('esp32', text);
    } else if (HubTables.appTopics.contains(topic) || _extToApp.contains(topic)) {
      _sendRole('app', text);
    } else {
      _sendRole('web', text);
    }
  }

  // ── control ─────────────────────────────────────────────────────────────
  void _onControl(Conn c, Map<String, dynamic> frame) {
    final action = frame['action'];
    final hadHolder = control.holder != null;
    bool changed;
    if (action == 'claim') {
      changed = control.claim(c, c.name);
    } else if (action == 'release') {
      changed = control.release(c);
    } else {
      return;
    }
    if (changed) {
      log('control: ${c.name} ${action == 'claim' ? 'drives' : 'let go'}');
      _controlChanged(stop: hadHolder);
    } else {
      c.send(control.notice(c));
    }
  }

  /// The holder changed: stop the robot (when someone was driving), tell every browser.
  void _controlChanged({bool stop = true}) {
    if (stop) _sendRole('esp32', frames.stopFrame());
    for (final w in _byRole['web']!) {
      w.send(control.notice(w));
    }
  }
}
