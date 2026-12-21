/// The smabo hub: the one WebSocket server everything connects to.
///
/// It speaks a rosbridge v2.0 subset:
///
///   1. connect to a path: the role's, `ws://<hub>:9090/web` (or `/app`,
///      `/esp32`), or for a program outside the phone any name of its
///      own (`/ros`, `/logger` …).
///      The path is who it is for as long as it stays connected (no pairing:
///      anyone on the LAN may connect)
///   2. subscribe to what it reads, then publish
///   3. `/hello` once; the hub answers on `/server/info`
///
/// Who gets a topic is decided by who asked for it: the hub hands what is
/// published to every connection that subscribed, never back to the sender.
/// web, app and esp32 send and read the topics of their tables; a program
/// outside any topic (its own too). What the hub itself says (`/server/info`, `/joint_info` …) no one else can send.
///
/// What the hub does besides:
///   - one browser drives at a time (control.dart)
///   - it uses what the devices (esp32) send for its own work, and only that:
///     /wheel_vels becomes /odom (unless [Hub.odomEnabled] is off, or the device
///     sends its own); /config becomes /joint_info (joints.dart),
///     /mobile_robot_info (mobile_robot.dart) and /sensor_info (obstacles.dart),
///     unless a device sends its own. The same topics from a program outside
///     are handed on and nothing more
///   - it takes in what is said to it: /hello, /tools/list, /tools/result,
///     /llm/prompt, the answers to the recordings it asked to recognise, and
///     /camera/snapshot/result
///   - web's /vision/config is a change asked of smabo-app and goes only there;
///     smabo-app then says the settings as they are
///
/// The esp32 role is whatever moves the robot, and there may be several (an
/// ESP32 with the wheels, a program on a PC with an arm): their joints make one
/// list, and each is forgotten when it leaves. All get the commands. One program may
/// connect both as a device and with its own connection; with the same `program`
/// in both `/hello`s it does not get its own data back.
///
/// Commands with a result (protocol.json `commands`): a command
/// (`/speech/say` …) is done by its handler (app), which answers on the result
/// topic with the same id.
///
/// Image processing runs in smabo-app. In the code `ext` is any program outside (smabo-ros
/// is one example); the hub assumes nothing about what it uses. Without one
/// the robot still drives, talks, sees and streams its camera.
///
/// LLM (llm/): the tool layer every tool call goes through, the conversation
/// host (when it is turned on) that answers what was said to the robot
/// (recognised where speech_input.dart says: on the phone, by a transcription
/// API or by an extension; the LLM off changes nothing there) and text
/// (`/llm/prompt`, `POST /llm/chat`), sending each answer as `/llm/response`; the
/// MCP server for LLM hosts outside, and the tools extensions register on
/// `/tools/list`.
///
/// HTTP on the same port: the device relay (gateway.dart), the MCP server
/// (`/mcp`), the settings of speech recognition (`/speech/config`), the tools
/// (`/tools/config`) and the LLM (`/llm/...`) and, when [Hub.web] is set,
/// smabo-web's built files.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'control.dart';
import 'frames.dart' as frames;
import 'gateway.dart';
import 'hello.dart';
import 'joints.dart';
import 'llm/agent.dart';
import 'llm/inbox.dart';
import 'llm/llm_service.dart';
import 'llm/tools.dart';
import 'mobile_robot.dart';
import 'obstacles.dart';
import 'origin.dart';
import 'speech_input.dart';
import 'odometry.dart';
import 'parts.dart';
import 'protocol.g.dart';

const hubName = 'smabo-hub';

/// rosbridge bookkeeping ops the hub does not need (what a client sends is
/// checked against its role's table instead).
const housekeepingOps = {'advertise', 'unadvertise'};

const roles = ['web', 'app', 'esp32', 'ext'];

// Topics a device publishes to say where its REST API is (kept for the relay)
const _urlTopics = {'esp32': '/config_url', 'app': '/phone/config_url'};
const _robotInfo = {'/joint_info', '/mobile_robot_info', '/sensor_info'}; // a device may say its own
const _appResults = {'/speech/say/result', '/robot_face/expression/result', _photo};
const _photo = '/camera/snapshot/result'; // kept in the hub: only the tool `look` gets it

/// The fixed role whose WebSocket path is [path] (e.g. `/web` → `web`), or null.
String? roleOfPath(String path) {
  for (final e in HubTables.endpoints.entries) {
    if (path == e.value || path == '${e.value}/') return e.key;
  }
  return null;
}

/// The name of the program outside the phone that connects to [path] (`/ros`:
/// ros), or null when it cannot be one. Any name will do.
String? programOfPath(String path) => RegExp(r'^/([A-Za-z0-9][A-Za-z0-9_-]{0,31})/?$').firstMatch(path)?[1];

/// May anyone outside send [topic]? (Not what only the hub says.)
bool _outsideMaySend(String topic) => !HubTables.serverOnly.contains(topic) && !HubTables.internal.contains(topic);

/// One open WebSocket.
class Conn {
  Conn(this.ws, String remote, this.role, {this.path = ''}) : remote = remote.startsWith('::ffff:') ? remote.substring(7) : remote;
  final WebSocket ws;

  /// The peer's address as the hub sees it (an IPv4-mapped IPv6 address is shown as IPv4).
  final String remote;

  /// When it connected (UNIX seconds).
  final int since = DateTime.now().millisecondsSinceEpoch ~/ 1000;

  /// web, app, esp32, or ext (a program outside the phone).
  final String role;

  /// ext: the name it connected with (the path without the slash).
  final String path;

  /// For the log.
  String get label => role == 'ext' ? path : role;
  Hello? hello;
  String name = '';
  final Set<String> previewPeers = {};

  /// What it says itself (`/joint_info`, `/mobile_robot_info`, `/sensor_info`, `/odom`) instead of the hub
  /// working it out from its `/config` and `/wheel_vels`.
  final Set<String> own = {};

  /// A device's joints and how it drives, as it said or from its `/config`.
  JointList? joints;
  MobileRobot? mobile;

  /// Where its distance sensors sit.
  List<Mount> sensors = const [];

  /// Which of its parts have sent data.
  final PartsSeen parts = PartsSeen();

  /// Topics it asked for (`subscribe`).
  final Set<String> subs = {};

  /// ext: topics it has sent (shown in smabo-web), and those that were refused (logged once each).
  final Set<String> sent = {};
  final Set<String> refused = {};
  static const _maxSent = 200;

  /// The fixed roles have their topics; a program outside any but the hub's own.
  bool mayRead(String topic) =>
      role == 'ext' ? !HubTables.internal.contains(topic) : HubTables.subscribe[role]?.contains(topic) ?? false;

  bool maySend(String topic) => role == 'ext' ? _outsideMaySend(topic) : HubTables.publish[role]?.contains(topic) ?? false;

  /// Notes that it sent [topic]; true the first time.
  bool noteSent(String topic) => sent.length < _maxSent && sent.add(topic);

  /// [text] (a publish of [topic]) when it asked for [topic].
  void publish(String topic, String text) {
    if (subs.contains(topic) && mayRead(topic)) send(text);
  }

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

  /// Off: `/wheel_vels` is passed on as it is and no `/odom` is made (a
  /// program outside may integrate it itself).
  bool odomEnabled = true;
  int _webCount = 0;

  // Where each device's REST API is: role → (url, connection that announced it)
  final Map<String, (String, Conn)> _deviceUrls = {};
  // The app's image-processing settings, for browsers that join later
  String? _visionConfigFrame;
  // What the robot is (/joint_info, /mobile_robot_info, /sensor_info) as last sent
  final Map<String, String> _robot = {};
  Conn? _driver; // the device that drives
  // Where the robot is, from a device's own /odom
  (double, double, double)? _ownPose;
  late final Gateway _gateway = Gateway(this);


  /// The tool layer, the conversation host and the MCP server (llm/).
  late final LlmService llm = LlmService(_HubToolHost(this), version: version, log: log, speech: speech)
    ..onReply = _reply
    ..inbox.resend = _replyAgain;

  /// Where speech becomes text (it works with the LLM off too).
  late final SpeechInput speech = SpeechInput(log: log)..onFailed = _speechFailed;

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
    log('listening on ws://${_server!.address.address}:${_server!.port}/<path> (${HubTables.endpoints.keys.join(', ')}, or any name for a program outside)');
  }

  Future<void> stop() async {
    _tellPrograms?.cancel();
    for (final set in _byRole.values) {
      for (final c in set.toList()) {
        await c.ws.close();
      }
    }
    await _server?.close(force: true);
    _server = null;
    _gateway.close();
    llm.close();
    speech.close();
  }

  // ── HTTP ────────────────────────────────────────────────────────────────
  Future<void> _onRequest(HttpRequest req) async {
    try {
      if (!await admit(req)) {
        log('refused ${req.method} ${req.uri.path} from a page of another site');
        return;
      }
      if (WebSocketTransformer.isUpgradeRequest(req)) {
        final role = roleOfPath(req.uri.path);
        final path = programOfPath(req.uri.path);
        if (role == null && path == null) {
          log('refused a connection to ${req.uri.path}: use a name such as /ros');
          req.response.statusCode = HttpStatus.notFound;
          await req.response.close();
          return;
        }
        final ws = await WebSocketTransformer.upgrade(req);
        ws.pingInterval = const Duration(seconds: 5);
        final remote = req.connectionInfo?.remoteAddress.address ?? '?';
        unawaited(_handleWs(Conn(ws, remote, role ?? 'ext', path: path ?? '')));
        return;
      }
      if (await speech.handle(req)) return;
      if (await llm.handle(req)) return;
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
    _join(c);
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
        if (op == 'subscribe' || op == 'unsubscribe') {
          _onSubscribe(c, frame);
          continue;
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
      _leave(c);
      await frames0.cancel();
    }
  }

  // ── joining and leaving ─────────────────────────────────────────────────
  String _infoFrame() => frames.pub('/server/info', {
        'protocol': HubTables.version,
        'server': hubName,
        'version': version,
        'in_app': inApp,
        'ext': extConnected,
        // the outside programs: where they connect from, what they said in /hello
        'exts': [
          for (final c in _byRole['ext']!)
            {
              'name': c.path,
              'addr': c.remote,
              'client': c.hello?.client ?? '',
              'version': c.hello?.version ?? '',
              'since': c.since,
              'publishes': c.sent.toList()..sort(),
              'reads': [for (final t in c.subs) if (c.mayRead(t)) t]..sort(),
            }
        ],
      });

  Timer? _tellPrograms;

  /// What a program outside sends or reads changed: told to the browsers a
  /// moment later (a program asks for many topics at once).
  void _programsChanged() =>
      _tellPrograms ??= Timer(const Duration(milliseconds: 300), () {
        _tellPrograms = null;
        _pub('web', '/server/info', _infoFrame());
      });

  void _sendRole(String role, String text) {
    for (final c in _byRole[role]!.toList()) {
      c.send(text);
    }
  }

  void _notifyWeb(String role, String event) => _sendRole('web', frames.notice(role, event, count(role)));

  void _join(Conn c) {
    final role = c.role;
    _byRole[role]!.add(c);
    log('${c.label} connected from ${c.remote} (total=${count(role)})');
    onClientsChanged?.call();
    if (role != 'web') {
      c.send(_infoFrame());
      _notifyWeb(role, 'connected');
      if (role == 'ext') {
        // ext: true, to the browsers and to smabo-app (it sends the audio and
        // video outside only while something is there)
        _pub('web', '/server/info', _infoFrame());
        _pub('app', '/server/info', _infoFrame());
      }
      return;
    }
    _webCount++;
    c.name = 'browser $_webCount';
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
    final role = c.role;
    _byRole[role]!.remove(c);
    log('${c.label} disconnected (total=${count(role)})');
    onClientsChanged?.call();
    final url = _deviceUrls[role];
    if (url != null && identical(url.$2, c)) _deviceUrls.remove(role);
    if (role == 'web') {
      // the camera stops sending to a closed browser
      for (final peer in c.previewPeers) {
        _pub('app', '/webrtc/preview', frames.pub('/webrtc/preview', {'enabled': false, 'peer': peer}));
      }
      if (control.release(c)) _controlChanged();
      return;
    }
    // one of several devices left: the robot is still there
    if (role != 'esp32' || count('esp32') == 0) _notifyWeb(role, 'disconnected');
    if (role == 'esp32') {
      if (c.own.contains('/odom')) _ownPose = null;
      if (count('esp32') == 0) llm.tools.motion.onEsp32Gone();
      llm.tools.senses.onDeviceGone(c);
      llm.tools.obstacles.onDeviceGone(c);
      _robotChanged();
    }
    if (role == 'app' && count('app') == 0) {
      _visionConfigFrame = null;
      llm.tools.senses.onAppGone();
    }
    if (role == 'ext') {
      llm.tools.removeOwner(c);
      _pub('web', '/server/info', _infoFrame()); // the list of outside programs
      if (!extConnected) _pub('app', '/server/info', _infoFrame());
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
    final role = c.role;
    if (frame['op'] != 'publish') {
      // an ESP32's notice etc. is shown to the browsers
      if (role != 'web') _sendRole('web', jsonEncode(frame));
      return;
    }
    final topic = frame['topic'];
    if (topic is! String) return;
    final t = topic;
    // a device may also say its robot's information and topics of its own
    final device = role == 'esp32' && (_robotInfo.contains(t) || _outsideMaySend(t));
    if (!device && !c.maySend(t)) {
      if (c.refused.length < 50 && c.refused.add(t)) log('${c.label} may not send $t; dropped');
      return;
    }
    if (role == 'ext' && c.noteSent(t)) _programsChanged();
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
        _fromApp(c, t, frame);
      case 'esp32':
        _fromEsp32(c, t, frame);
      case 'ext':
        _fromExt(c, t, frame);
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
    if (c.role == 'ext') _pub('web', '/server/info', _infoFrame()); // its name in the list
    if (c.role != 'web') _sendRole('web', h.notice(c.role));
  }

  /// Topics not handed to ext even though it reads them: what the phone's
  /// user chose not to send outside (e.g. `/speech_to_text`).
  Set<String> extWithheld = {};

  /// A publish of [topic] to the connections of [role] that asked for it.
  /// Not back to [from] (the sender), and not to the ext connection of the
  /// same program (a program that is also a device does not get its own data
  /// back); to ext, not what the phone's user chose to keep in ([extWithheld]).
  void _pub(String role, String topic, String text, {Conn? from}) {
    if (role == 'ext' && extWithheld.contains(topic)) return;
    final program = from?.hello?.program;
    for (final c in _byRole[role]!.toList()) {
      if (identical(c, from)) continue;
      if (role == 'ext' && program != null && c.hello?.program == program) continue;
      c.publish(topic, text);
    }
  }

  /// A publish of [topic] to everyone who asked for it.
  void _relay(String topic, String text, {Conn? from}) {
    for (final role in roles) {
      _pub(role, topic, text, from: from);
    }
  }

  /// A client asks for a topic (or stops).
  /// What the hub keeps (the robot's information, the image processing's
  /// settings) is sent at once.
  void _onSubscribe(Conn c, Map<String, dynamic> frame) {
    final topic = frame['topic'];
    if (topic is! String) return;
    if (frame['op'] == 'unsubscribe') {
      if (c.subs.remove(topic) && c.role == 'ext') _programsChanged();
      return;
    }
    if (!c.mayRead(topic)) {
      log('${c.label} may not read $topic');
      return;
    }
    if (c.subs.length >= 1000 || !c.subs.add(topic)) return;
    if (c.role == 'ext') _programsChanged();
    final kept = _robot[topic] ?? (topic == '/vision/config' ? _visionConfigFrame : null);
    if (kept != null) c.send(kept);
  }

  /// A command to the robot, to everyone who asked for it.
  void _command(Map<String, dynamic> frame, {Conn? from}) {
    final topic = frame['topic'] as String, text = jsonEncode(frame);
    _pub('esp32', topic, text, from: from);
    _pub('ext', topic, text, from: from);
  }

  void _fromWeb(Conn c, String topic, Map<String, dynamic> frame) {
    if (controlTopics.contains(topic) && !isStop(frame)) {
      final (allowed, changed) = control.allow(c, c.name);
      if (changed) _controlChanged(stop: false); // nobody was driving
      if (!allowed) return; // another browser drives
    }
    if (controlTopics.contains(topic) && llm.tools.moving != null) {
      // a hand on the controls (also a stop) ends what the LLM is doing
      llm.tools.stopMoves(isStop(frame) ? ToolReason.stopped : ToolReason.drivenFromBrowser);
    }
    final text = jsonEncode(frame);
    if (topic == '/webrtc/preview') {
      final d = frames.msgOf(frame);
      final peer = d['peer'];
      if (peer is String) {
        d['enabled'] == true ? c.previewPeers.add(peer) : c.previewPeers.remove(peer);
      }
    }
    if (topic == '/vision/config') {
      _pub('app', topic, text, from: c); // a change asked of smabo-app, not the settings themselves
    } else if (controlTopics.contains(topic)) {
      _command(frame, from: c);
    } else {
      _relay(topic, text, from: c);
    }
  }

  /// Another program (the app's tracking, an extension) commands the motors
  /// the hub's own moving tool is using: that tool ends.
  void _otherDriver(String topic) {
    final m = llm.tools.motion;
    if (topic == '/cmd_vel' ? m.driving : m.movingServo) m.abort(ToolReason.otherDriver);
  }

  void _fromApp(Conn c, String topic, Map<String, dynamic> frame) {
    if (_appResults.contains(topic)) llm.tools.onAppResult(frame);
    if (topic == _photo) return;
    final text = jsonEncode(frame);
    if (topic == '/phone/config') {
      final voice = frames.dataJson(frame)['voice'];
      if (voice is Map && voice['stt_locale'] is String) speech.locale = voice['stt_locale'] as String;
    }
    if (topic == '/speech/audio' && speech.config.source == 'api') unawaited(_transcribe(frame));
    if (topic == '/speech/audio') {
      if (!extWithheld.contains(topic)) {
        // withheld: e.g. kept for the hub's own speech-to-text
        final id = extConnected ? speech.askExtension() : null;
        _pub('ext', topic, id == null ? text : jsonEncode({...frame, 'msg': {...frame['msg'] as Map, 'id': id}}), from: c);
      }
      return;
    }
    if (controlTopics.contains(topic)) {
      // tracking a face or a marker: like smabo-app's vision, not held by
      // the browsers' control
      _otherDriver(topic);
      _command(frame, from: c);
      return;
    }
    if (topic == '/vision/config') {
      _visionConfigFrame = text;
      llm.tools.senses.onVisionConfig(frames.dataJson(frame));
    } else if (topic == '/vision/detections' && frame['msg'] is Map) {
      llm.tools.senses.onDetections(frame['msg'] as Map);
    } else if (topic == '/imu/data' && frame['msg'] is Map) {
      llm.tools.senses.onImu(frame['msg'] as Map);
    } else if (topic == '/gps/fix' && frame['msg'] is Map) {
      llm.tools.senses.onGps(frame['msg'] as Map);
    }
    void tell() => _relay(topic, text, from: c);

    if (topic == '/speech_to_text' && speech.config.source == 'phone') {
      _heard(frames.textOf(frames.msgOf(frame), 'text') ?? '', tell: tell);
    } else {
      tell();
    }
  }

  void _fromEsp32(Conn c, String topic, Map<String, dynamic> frame) {
    if (topic == '/joint_info' || topic == '/mobile_robot_info' || topic == '/sensor_info') {
      _ownRobot(c, topic, frame);
      return;
    }
    final text = jsonEncode(frame);
    final msg = frame['msg'] is Map ? frame['msg'] as Map : const {};
    double n(Object? v) => v is num ? v.toDouble() : 0.0;
    if (topic == '/joint_states') llm.tools.motion.onJointStates(msg);
    if (topic == '/scan') {
      llm.tools.senses.onScan(c, msg);
      llm.tools.obstacles.onScan(c, msg);
    }
    if (topic == '/range') llm.tools.obstacles.onRange(c, msg);
    if (topic == '/wheel_vels') c.parts.onWheelVel(msg);
    if (topic == '/odom') {
      final pose = frames.poseOf(msg);
      if (pose == null) return;
      c.own.add('/odom');
      _ownPose = pose;
      llm.tools.motion.onOdom(pose);
    } else if (topic == '/wheel_vels' && !_says('/odom') && (_driver == null || identical(_driver, c))) {
      final r = odom.integrate(n(msg['left']), n(msg['right']), n(msg['dt']));
      if (r != null) {
        llm.tools.motion.onOdom((r.x, r.y, r.theta));
        if (odomEnabled) {
          final o = frames.odom(r);
          _relay('/odom', o, from: c);
        }
      }
    }
    _relay(topic, text, from: c);
    if (topic == '/config') {
      final cfg = frames.dataJson(frame);
      if (cfg.isEmpty) return;
      c.parts.onConfig(cfg);
      if (!c.own.contains('/joint_info')) c.joints = JointList.fromEsp32(cfg);
      if (!c.own.contains('/mobile_robot_info')) c.mobile = MobileRobot.fromEsp32(cfg);
      if (!c.own.contains('/sensor_info')) c.sensors = Mount.fromEsp32(cfg);
      _robotChanged();
    }
  }

  /// Whether a device says [topic] itself.
  bool _says(String topic) => _byRole['esp32']!.any((d) => d.own.contains(topic));

  /// A device that knows its joints or how it drives itself: taken as it is.
  void _ownRobot(Conn c, String topic, Map<String, dynamic> frame) {
    final raw = frames.msgOf(frame);
    final joints = topic == '/joint_info' ? JointList.parse(raw) : null;
    final mobile = topic == '/mobile_robot_info' ? MobileRobot.parse(raw) : null;
    final sensors = topic == '/sensor_info' ? Mount.parse(raw) : null;
    if (joints == null && mobile == null && sensors == null) {
      log('$topic from ${c.remote}: not in the form of $topic; ignored');
      return;
    }
    c.own.add(topic);
    if (joints != null) c.joints = joints;
    if (mobile != null) c.mobile = mobile;
    if (sensors != null) c.sensors = sensors;
    _robotChanged();
  }

  /// A device told its joints or how it drives, or left: puts together what the robot is.
  void _robotChanged() {
    final devices = _byRole['esp32']!;
    final motion = llm.tools.motion;
    // what a device says itself comes before what its /config says
    List<Conn> first(String topic) => [
          ...devices.where((d) => d.own.contains(topic)),
          ...devices.where((d) => !d.own.contains(topic)),
        ];
    final lists = [for (final d in first('/joint_info')) if (d.joints != null) d.joints!];
    final mobiles = [for (final d in first('/mobile_robot_info')) if (d.mobile != null) d];
    final driver = mobiles.where((d) => d.own.contains('/mobile_robot_info') || d.mobile!.enabled).firstOrNull ?? mobiles.firstOrNull;
    if (!identical(driver, _driver) && _driver != null && motion.driving) {
      motion.abort(ToolReason.esp32NotConnected); // the one that was driving
    }
    _driver = driver;
    final joints = lists.isEmpty ? null : JointList.merge(lists);
    motion
      ..onJoints(joints ?? const JointList([], enabled: false))
      ..onMobileRobot(driver?.mobile);
    odom.robot = driver?.mobile ?? odom.robot;
    _announce('/joint_info', joints?.toJson());
    _announce('/mobile_robot_info', driver?.mobile!.toJson());
    llm.tools.obstacles.onMounts({for (final d in devices) d: d.sensors});
    final sensors = [for (final d in devices) for (final s in d.sensors) s.toJson()];
    _announce('/sensor_info', sensors.isEmpty && !_robot.containsKey('/sensor_info') ? null : {'sensors': sensors});
  }

  /// To everyone who reads [topic], when it changed; null: not known any more.
  void _announce(String topic, Map<String, dynamic>? data) {
    if (data == null) {
      _robot.remove(topic);
      return;
    }
    final text = frames.pub(topic, data);
    if (_robot[topic] == text) return;
    _robot[topic] = text;
    _relay(topic, text);
  }

  void _fromExt(Conn c, String topic, Map<String, dynamic> frame) {
    if (topic == '/tools/list') {
      llm.tools.register(c, frame, c.send);
      return;
    }
    if (topic == '/tools/result') {
      llm.tools.onToolResult(c, frame);
      return;
    }
    if (topic == '/llm/prompt') {
      final input = LlmInput.parse(frames.msgOf(frame));
      if (input != null) unawaited(llm.inbox.take(_programOf(c), input));
      return;
    }
    if (topic == '/speech_to_text') {
      _extRecognized(c, frame);
      return;
    }
    final text = jsonEncode(frame);
    if (controlTopics.contains(topic)) {
      _otherDriver(topic);
      _command(frame, from: c);
    } else {
      _relay(topic, text, from: c);
    }
  }

  // ── speech recognition (speech_input.dart) ──────────────────────────────
  /// What was said has become text. It goes two ways: to whoever shows or uses
  /// it, as `/speech_to_text` ([tell]), and to the conversation host, which
  /// answers while the LLM is on.
  void _heard(String text, {required void Function() tell, String? id}) {
    tell();
    unawaited(llm.agent.hear(text, id: id ?? speech.newId()));
  }

  /// A recording from the phone, to the transcription API.
  Future<void> _transcribe(Map<String, dynamic> frame) async {
    final wav = frames.textOf(frames.msgOf(frame), 'data');
    if (wav == null) return;
    final text = await speech.transcribe(wav);
    if (text == null) return;
    _heard(text, tell: () {
      final out = frames.pub('/speech_to_text', {'text': text});
      _relay('/speech_to_text', out);
    });
  }

  /// An extension's `/speech_to_text`: with the id of a recording it was
  /// asked to recognise, the text also goes to the conversation host; without
  /// one it only tells what was heard.
  void _extRecognized(Conn c, Map<String, dynamic> frame) {
    final msg = frames.msgOf(frame);
    final id = frames.textOf(msg, 'id');
    final text = (frames.textOf(msg, 'text') ?? '').trim();
    void tell() => _relay('/speech_to_text', jsonEncode(frame), from: c);
    final asked = id != null && speech.takeAnswer(id);
    final error = frames.textOf(msg, 'error');
    if (asked && error != null) {
      speech.failed('the extension could not recognise it: $error');
    } else if (text.isNotEmpty) {
      asked ? _heard(text, tell: tell, id: id) : tell();
    }
  }

  /// Speech could not be recognised: the robot says so when it would have
  /// answered, and the browsers are told why.
  void _speechFailed(String error) {
    _sendRole('web', jsonEncode({'op': 'notice', 'source': 'speech', 'event': 'failed', 'message': error}));
    if (llm.config.enabled) {
      unawaited(llm.tools.call(BuiltinTools.say, {'text': llm.config.failureLine}, caller: 'agent'));
    }
  }

  /// The conversation host answered: `/llm/response` to the browsers and
  /// extensions. The id an extension asked with goes back to that one only:
  /// another program may be using the same.
  void _reply(AgentReply r) {
    String out(bool withId) => frames.pub('/llm/response', r.toJson(withId: withId));
    _pub('web', '/llm/response', out(r.asker == null));
    if (extWithheld.contains('/llm/response')) return;
    for (final c in _byRole['ext']!.toList()) {
      c.publish('/llm/response', out(r.asker == null || r.asker == _programOf(c)));
    }
  }

  /// An answer given before, once more, to the program that asked.
  void _replyAgain(AgentReply r) {
    final out = frames.pub('/llm/response', r.toJson());
    for (final c in _byRole['ext']!.toList()) {
      if (r.asker == _programOf(c)) c.publish('/llm/response', out);
    }
  }

  /// The program behind [c], the same after it connects again (when it said
  /// who it is in `/hello`).
  static Object _programOf(Conn c) {
    final h = c.hello;
    return h == null ? c : (c.remote, h.client, h.program);
  }

  /// For the tool layer's get_status: which parts are there is told from the
  /// data that comes, and from the ESP32's `GET /status` when it has one.
  Future<Map<String, dynamic>> robotStatus() async {
    final motion = llm.tools.motion;
    final status = count('esp32') > 0 ? await _esp32Status() : null;
    final pose = _ownPose ?? (odom.x, odom.y, odom.theta);
    return {
        'phone_app': count('app') > 0,
        'esp32': count('esp32') > 0,
        'extensions': [for (final c in _byRole['ext']!) c.hello?.client ?? c.path],
        'driven_from_browser': control.holder != null,
        if (count('esp32') > 0) ...{
          'parts': partsInWords(
            [for (final d in _byRole['esp32']!) d.parts],
            scanning: llm.tools.senses.scanning,
            wheelSensors: _says('/odom') || _driver == null ? null : _driver!.mobile?.measured,
            servosSilent: motion.servoAngles.isNotEmpty && !motion.readsPositions,
            status: status,
          ),
          'parts_note': '${motion.readsPositions ? 'wheel motors' : 'servos and wheel motors'} send nothing back: '
              'whether they are plugged in cannot be told',
          'drive': motion.driveMode ?? 'unknown',
          'servos_deg': motion.servosOn
              ? {for (final e in motion.servoAngles.entries) e.key: e.value?.round()}
              : 'off',
          if (motion.armStatus case final arms when arms.isNotEmpty) 'arms': arms,
        },
        if (llm.tools.moving != null) 'moving': llm.tools.moving,
        if (count('esp32') > 0 && (odomEnabled || _ownPose != null))
          'odometry': {
            'x_m': double.parse(pose.$1.toStringAsFixed(3)),
            'y_m': double.parse(pose.$2.toStringAsFixed(3)),
            'theta_rad': double.parse(pose.$3.toStringAsFixed(3)),
          },
      };
  }

  /// The ESP32's `GET /status`, or null when it has none.
  Future<Map?> _esp32Status() async {
    final url = deviceUrl('esp32');
    if (url == null) return null;
    const wait = Duration(seconds: 2);
    final http = HttpClient()..connectionTimeout = wait;
    try {
      final res = await (await http.getUrl(Uri.parse('$url/status')).timeout(wait)).close().timeout(wait);
      final j = jsonDecode(await utf8.decodeStream(res).timeout(wait));
      return res.statusCode == 200 && j is Map ? j : null;
    } catch (_) {
      return null;
    } finally {
      http.close(force: true);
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
    if (stop) {
      final s = frames.stopFrame();
      _relay('/cmd_vel', s);
    }
    for (final w in _byRole['web']!) {
      w.send(control.notice(w));
    }
  }
}

/// The tool layer's view of the hub.
class _HubToolHost implements ToolHost {
  _HubToolHost(this.hub);
  final Hub hub;

  @override
  void sendToApp(String frame) => hub._relay((jsonDecode(frame) as Map)['topic'] as String, frame);

  @override
  bool get appConnected => hub.count('app') > 0;

  @override
  String? get appUrl => hub.deviceUrl('app');

  @override
  Future<Map<String, dynamic>> status() => hub.robotStatus();

  @override
  void sendToEsp32(String frame) => hub._command((jsonDecode(frame) as Map).cast<String, dynamic>());

  @override
  bool get esp32Connected => hub.count('esp32') > 0;

  @override
  bool get drivenFromBrowser => hub.control.holder != null;

  @override
  void log(String message) => hub.log(message);
}
