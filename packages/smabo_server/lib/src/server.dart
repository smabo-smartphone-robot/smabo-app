/// The smabo server: the one WebSocket server everything connects to.
///
/// It speaks a rosbridge v2.0 subset:
///
///   1. connect to `ws://<server>:9090` (no pairing: anyone on the LAN may; the path does not matter)
///   2. `subscribe` to what it reads, then `publish`
///   3. `/hello` once, to be shown by name (router.dart treats everyone the same)
///
/// This file only opens the door and puts the parts together. Each part looks
/// at topics, not at who is connected:
///
///   router.dart        hands what is published to whoever asked for it
///   robot.dart         the robot, from the devices that say what they are of
///                      it
///   readings.dart      sensor values, batteries and the state of parts, for get_status
///   emergency_stop.dart  the emergency stop: no command that moves is handed on
///   operators.dart     one operating screen drives at a time
///   conversation.dart  speech, the LLM and the tools
///   llm/               the tool layer, the conversation host, the MCP server
///   gateway.dart       the relay to the devices' REST APIs; smabo-web's files
///
/// What the server itself says of the connections: `/server/info` (its protocol and
/// version, on connecting) and `/server/clients` (who is connected).
///
/// HTTP on the same port: the device relay (`/devices/<name>/...`), the MCP server
/// (`/mcp`), the settings of speech recognition (`/speech/config`), the tools
/// (`/tools/config`) and the LLM (`/llm/...`) and, when [Server.web] is set,
/// smabo-web's built files.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'conn.dart';
import 'conversation.dart';
import 'emergency_stop.dart';
import 'frames.dart' as frames;
import 'gateway.dart';
import 'llm/llm_service.dart';
import 'llm/tools.dart';
import 'operators.dart';
import 'origin.dart';
import 'protocol.g.dart';
import 'readings.dart';
import 'robot.dart';
import 'router.dart';
import 'speech_input.dart';

const serverName = 'smabo-server';

/// One connection, as `/server/clients` tells it.
typedef ClientInfo = ({String name, String version, String addr, bool rest, bool robot, Set<String> reads});

class Server {
  /// [web]: serve smabo-web's built files on plain GET requests.
  Server({this.web, this.version = '0.4.0', this.inApp = false, void Function(String)? log})
      : log = log ?? ((m) => stderr.writeln('[server] $m')) {
    // each registers the topics it uses
    router = Router(this.log)..onChanged = _clientsChanged;
    speech = SpeechInput(log: this.log);
    llm = LlmService(_ToolHost(this), version: version, log: this.log, speech: speech);
    robot = Robot(router, llm.tools, this.log);
    readings = Readings(router);
    emergencyStop = EmergencyStop(router, llm.tools, this.log);
    operators = Operators(router, llm.tools, this.log);
    Conversation(router, llm, speech, tellPeople: operators.tell);
    router.on('/hello', _onHello);
  }

  final WebFiles? web;
  final String version;

  /// Running inside smabo-app (not the CLI on a PC): browsers then treat
  /// the server and the app as one.
  final bool inApp;
  final void Function(String) log;

  late final Router router;
  late final Robot robot;
  late final Readings readings;
  late final EmergencyStop emergencyStop;
  late final Operators operators;

  /// The tool layer, the conversation host and the MCP server (llm/).
  late final LlmService llm;

  /// Where speech becomes text (it works with the LLM off too).
  late final SpeechInput speech;
  late final Gateway _gateway = Gateway(this);
  HttpServer? _server;

  /// Called after who is connected, or what they use, changed.
  void Function()? onClientsChanged;

  /// Topics kept from everything but the operating screens: what the phone's user chose
  /// not to send outside (e.g. `/speech_to_text`).
  set withheld(Set<String> topics) => router.withheld = topics;

  int get port => _server?.port ?? 0;

  Future<void> start({Object address = '0.0.0.0', int port = 9090}) async {
    _server = await HttpServer.bind(address, port, shared: true);
    _server!.listen(_onRequest);
    log('listening on ws://${_server!.address.address}:${_server!.port}');
  }

  Future<void> stop() async {
    router.close();
    for (final c in router.clients.toList()) {
      await c.ws.close();
    }
    router.close();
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
        final ws = await WebSocketTransformer.upgrade(req);
        ws.pingInterval = const Duration(seconds: 5);
        unawaited(_handleWs(Conn(ws, req.connectionInfo?.remoteAddress.address ?? '?')));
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
    final incoming = StreamIterator(c.ws);
    router.join(c);
    c.send(_info);
    try {
      while (await incoming.moveNext()) {
        final data = incoming.current;
        if (data is! String) continue;
        Object? decoded;
        try {
          decoded = jsonDecode(data);
        } on FormatException {
          continue;
        }
        if (decoded is! Map) continue;
        final frame = decoded.cast<String, dynamic>();
        if (router.take(c, frame)) continue;
        switch (frame['op']) {
          case 'control':
            operators.onControl(c, frame);
          case 'notice': // a device's words for the people, e.g. a part that does not answer
            operators.tell(jsonEncode({...frame, 'source': c.name}));
        }
      }
    } catch (e) {
      log('connection from ${c.name} failed: $e');
    } finally {
      router.leave(c);
      await incoming.cancel();
    }
  }

  // ── who is connected ────────────────────────────────────────────────────
  late final String _info = frames.pub('/server/info', {
    'protocol': ServerTables.version,
    'server': serverName,
    'version': version,
    'in_app': inApp,
  });

  bool _onHello(Conn c, Map<String, dynamic> msg, Map<String, dynamic> _) {
    c.onHello(msg);
    log(c.speaksOurs
        ? '${c.remote} is ${c.name} ${c.version}'
        : '${c.remote} is ${c.name} ${c.version}, which speaks protocol ${c.protocol}; '
            'the server speaks ${ServerTables.version}, so some features may not work');
    router.changed();
    return false;
  }

  List<ClientInfo> get clients => [
        for (final c in router.clients)
          (name: c.name, version: c.version, addr: c.remote, rest: c.httpPort > 0, robot: robot.has(c), reads: {...c.subs})
      ];

  void _clientsChanged() {
    router.keep(
        '/server/clients',
        frames.pub('/server/clients', {
          'clients': [
            for (final c in router.clients)
              {
                'name': c.name,
                'version': c.version,
                'protocol': c.protocol,
                'addr': c.remote,
                'http_port': c.httpPort,
                'since': c.since,
                'robot': robot.has(c),
                'publishes': c.sent.toList()..sort(),
                'reads': c.subs.toList()..sort(),
              }
          ],
        }));
    onClientsChanged?.call();
  }

  // ── REST APIs of the devices ────────────────────────────────────────────
  /// The REST API of the client called [name] (of several, the last that connected), or null.
  String? deviceUrl(String name) =>
      router.clients.where((c) => c.name == name && c.url != null).lastOrNull?.url;

  /// The last REST request relayed to each client, by name: when, and whether it answered.
  final Map<String, (DateTime, bool)> restLast = {};

  /// A REST request to [name] was relayed ([ok]: it answered).
  void restRelayed(String name, bool ok) {
    restLast[name] = (DateTime.now(), ok);
    onClientsChanged?.call();
  }

  // ── for the tool layer ──────────────────────────────────────────────────
  /// get_status: which parts are there is told from the data that comes, and
  /// from a device's `GET /status` when it has one.
  Future<Map<String, dynamic>> _status() async => {
        'connected': {for (final c in router.clients) c.name}.toList(),
        'robot_connected': robot.connected,
        'driven_from_browser': operators.driving,
        if (emergencyStop.on) 'emergency_stop': true,
        ...robot.inWords(await _deviceStatus()),
        ...readings.inWords(),
        if (llm.tools.moving != null) 'moving': llm.tools.moving,
      };

  /// The first device's `GET /status` that answers, or null.
  Future<Map?> _deviceStatus() async {
    const wait = Duration(seconds: 2);
    for (final url in robot.urls) {
      final http = HttpClient()..connectionTimeout = wait;
      try {
        final res = await (await http.getUrl(Uri.parse('$url/status')).timeout(wait)).close().timeout(wait);
        final j = jsonDecode(await utf8.decodeStream(res).timeout(wait));
        if (res.statusCode == 200 && j is Map) return j;
      } catch (_) {
        // it has none, or did not answer
      } finally {
        http.close(force: true);
      }
    }
    return null;
  }
}

/// The tool layer's view of the server.
class _ToolHost implements ToolHost {
  _ToolHost(this.server);
  final Server server;

  @override
  void send(String topic, String frame) => server.router.send(topic, frame);

  @override
  bool answers(String command) =>
      server.router.clients.any((c) => c.subs.contains(command) && c.sends('$command/result'));

  @override
  String? urlOf(String command) => server.router.clients.where((c) => c.subs.contains(command)).map((c) => c.url).nonNulls.firstOrNull;

  @override
  Future<Map<String, dynamic>> status() => server._status();

  @override
  bool get robotConnected => server.robot.connected;

  @override
  bool get drivenFromBrowser => server.operators.driving;

  @override
  bool get emergencyStopped => server.emergencyStop.on;

  @override
  void log(String message) => server.log(message);
}
