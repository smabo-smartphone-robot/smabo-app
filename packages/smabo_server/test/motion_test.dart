import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:smabo_server/smabo_server.dart';
import 'package:test/test.dart';

import 'mcu_info.dart';
import 'helpers.dart';

Map<String, dynamic> data(Map<String, dynamic> frame) =>
    (frame['msg'] as Map).cast<String, dynamic>();

Map<String, dynamic> config({String drive = 'encoder', bool servos = true}) => {
      'modes': {'encoder_drive': drive == 'encoder', 'dc_drive': drive == 'dc', 'servos': servos},
      'dc': {'wheel_separation': 0.13, 'max_linear': 0.3, 'max_angular': 1.5},
      'servos': {
        'joints': {
          'neck': {'min_angle': -45, 'max_angle': 45, 'init_angle': 0, 'enabled': true},
          'spare': {'min_angle': -90, 'max_angle': 90, 'enabled': false},
        }
      },
    };

/// An smabo-mcu whose wheels follow `/cmd_vel` ([follows]) and report it (`/odom` and the wheels' `/joint_states`).
class FakeRobot {
  FakeRobot(this.c, {this.follows = true}) {
    _timer = Timer.periodic(const Duration(milliseconds: 25), (_) {
      for (final f in c.inbox) {
        if (f['topic'] == '/cmd_vel') {
          _v = ((f['msg']['linear'] as Map)['x'] as num).toDouble();
          _w = ((f['msg']['angular'] as Map)['z'] as num).toDouble();
          sent.add((_v, _w));
        }
        if (f['topic'] == '/joint_trajectory') servo.add((f['msg'] as Map).cast<String, dynamic>());
      }
      c.inbox.clear();
      final v = follows ? _v : 0.0, w = follows ? _w : 0.0;
      forward += v * 0.025;
      turned += w * 0.025;
      _x += v * 0.025 * math.cos(turned);
      _y += v * 0.025 * math.sin(turned);
      c.send(pub('/odom', odomAt(_x, _y, turned)));
      c.send(pub('/joint_states', wheelsAt(v - w * 0.065, v + w * 0.065)));
    });
  }
  final TestWs c;
  final bool follows;
  late final Timer _timer;
  double _v = 0, _w = 0, _x = 0, _y = 0, forward = 0, turned = 0;
  final sent = <(double, double)>[];
  final servo = <Map<String, dynamic>>[];
  bool get still => _v == 0 && _w == 0;

  Future<void> close() async {
    _timer.cancel();
    await c.close();
  }
}

Future<FakeRobot> robot(Server server, {Map<String, dynamic>? cfg, bool follows = true}) async {
  final c = await mcu(server);
  describe(c, cfg ?? config());
  for (var i = 0; i < 100 && server.llm.tools.motion.driveMode == null; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  return FakeRobot(c, follows: follows);
}

/// Waits (up to 3 s) until [ok].
Future<void> until(bool Function() ok) async {
  for (var i = 0; i < 300 && !ok(); i++) {
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  expect(ok(), isTrue, reason: 'waited 3 s');
}

/// An LLM that answers with the next of [replies] and keeps what it was sent.
class Scripted implements LlmClient {
  Scripted(this.replies);
  final List<Object> replies; // LlmReply or LlmError
  final histories = <List<LlmMessage>>[];
  final systems = <String>[];
  final offered = <List<String>>[];
  void Function()? onAsked;
  @override
  Future<LlmReply> generate(String system, List<LlmMessage> history, List<ToolDef> tools) async {
    systems.add(system);
    histories.add(List.of(history));
    offered.add([for (final t in tools) t.name]);
    onAsked?.call();
    final r = replies.removeAt(0);
    if (r is LlmError) throw r;
    return r as LlmReply;
  }

  @override
  void close() {}
}

LlmReply callTool(String name, [Map<String, dynamic> args = const {}]) => LlmReply('', [ToolCall('c1', name, args)]);

void main() {
  late Server server;
  ToolExecutor tools() => server.llm.tools;
  Future<ToolResult> call(String name, [Map<String, dynamic> args = const {}]) => tools().call(name, args, caller: 'test');
  Future<List<String>> names() async => [for (final t in await tools().list()) t.name];
  setUp(() async {
    server = await startServer();
    server.llm.tools.permissions.allowMotion = true;
  });
  tearDown(() => server.stop());

  group('what is offered', () {
    test('moving tools only when allowed and the parts are on', () async {
      server.llm.tools.permissions.allowMotion = false;
      final r = await robot(server);
      expect(await names(), ['say', 'set_expression', 'get_status']);
      expect((await call('move', {'distance_m': 0.1})).reason, ToolReason.movesNotAllowed);
      server.llm.tools.permissions.allowMotion = true;
      expect(await names(), ['say', 'set_expression', 'get_status', 'move', 'turn', 'move_servo', 'stop']);
      tools().motion.onMobileRobot(MobileRobot.parse(mobileInfo(config(drive: 'off'))));
      expect(await names(), ['say', 'set_expression', 'get_status', 'move_servo', 'stop']);
      expect((await call('move', {'distance_m': 0.1})).reason, ToolReason.driveOff);
      final off = config(drive: 'off', servos: false);
      tools().motion
        ..onMobileRobot(MobileRobot.parse(mobileInfo(off)))
        ..onJoints(JointList.parse(jointInfo(off))!);
      expect(await names(), ['say', 'set_expression', 'get_status']);
      await r.close();
      await until(() => !server.robot.connected);
      expect((await call('move', {'distance_m': 0.1})).reason, ToolReason.noRobot);
    });

    test('out of range is refused before anything moves', () async {
      final r = await robot(server);
      expect((await call('move', {'distance_m': 5})).reason, startsWith(ToolReason.invalidArgs));
      expect((await call('turn', {'angle_deg': 720})).reason, startsWith(ToolReason.invalidArgs));
      expect((await call('move_servo', {'joint': 'neck', 'angle_deg': 80})).reason, contains('-45 to 45'));
      expect((await call('move_servo', {'joint': 'spare', 'angle_deg': 0})).reason, startsWith(ToolReason.invalidArgs));
      expect(r.sent, isEmpty);
      await r.close();
    });
  });

  group('driving', () {
    test('moves the distance by the encoders, slowly, then stops', () async {
      final r = await robot(server);
      final res = await call('move', {'distance_m': -0.12});
      expect(res.ok, isTrue, reason: res.text);
      expect(res.text, contains('measured'));
      await until(() => r.still);
      expect(r.forward, closeTo(-0.12, 0.03));
      expect([for (final s in r.sent) s.$1.abs()].every((v) => v <= Motion.maxLinear), isTrue);
      await r.close();
    });

    test('turns by the angle, left is positive', () async {
      final r = await robot(server);
      expect((await call('turn', {'angle_deg': 45})).ok, isTrue);
      await until(() => r.still);
      expect(r.turned, closeTo(0.785, 0.12));
      await r.close();
    });

    test('without encoders it goes by time and says so', () async {
      final r = await robot(server, cfg: config(drive: 'dc'));
      final sw = Stopwatch()..start();
      final res = await call('move', {'distance_m': 0.06});
      expect(sw.elapsedMilliseconds, inInclusiveRange(350, 900)); // 0.06 m at 0.15 m/s
      expect(res.text, contains('nothing measured it'));
      await until(() => r.still && r.sent.length > 3);
      await r.close();
    });

    test('gives up when the wheels do not turn', () async {
      final r = await robot(server, follows: false);
      final res = await call('move', {'distance_m': 0.5});
      expect(res.reason, ToolReason.wheelsNotTurning);
      await until(() => r.still);
      await r.close();
    });

    test('a browser\'s hand on the controls ends it; driving from a browser refuses it', () async {
      final r = await robot(server);
      final w = await web(server);
      final going = call('move', {'distance_m': 1});
      await until(() => r.sent.isNotEmpty);
      w.send(pub('/cmd_vel', twist));
      final res = await going;
      expect(res.reason, ToolReason.drivenFromBrowser);
      expect(res.text, contains('moved'));
      expect((await call('move', {'distance_m': 0.1})).reason, ToolReason.drivenFromBrowser);
      await w.close();
      await r.close();
    });

    test('a browser\'s stop ends it without taking control', () async {
      final r = await robot(server);
      final w = await web(server);
      final going = call('move', {'distance_m': 1});
      await until(() => r.sent.isNotEmpty);
      w.send(pub('/cmd_vel', {'linear': {'x': 0}, 'angular': {'z': 0}}));
      expect((await going).reason, ToolReason.stopped);
      await until(() => r.still);
      expect(server.operators.driving, isFalse);
      await w.close();
      await r.close();
    });

    test('ends when another program drives, smabo-mcu goes, or motion is turned off', () async {
      final r = await robot(server);
      final e = await ext(server);
      var going = call('move', {'distance_m': 1});
      await until(() => r.sent.isNotEmpty);
      e.send(pub('/cmd_vel', twist));
      expect((await going).reason, ToolReason.otherDriver);
      await e.close();

      r.sent.clear();
      going = call('move', {'distance_m': 1});
      await until(() => r.sent.isNotEmpty);
      expect((await call('turn', {'angle_deg': 5})).reason, ToolReason.alreadyMoving);
      expect(await server.llm.changePermissions({'allow_motion': false}), isNull);
      expect((await going).reason, ToolReason.turnedOff);

      server.llm.tools.permissions.allowMotion = true;
      going = call('move', {'distance_m': 1});
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await r.close();
      expect((await going).reason, ToolReason.noRobot);
    });

    test('turning the LLM off ends only what the conversation started', () async {
      final r = await robot(server);
      server.llm.config.enabled = true;
      var going = tools().call('move', {'distance_m': 1}, caller: 'mcp');
      await until(() => r.sent.isNotEmpty);
      expect(await server.llm.change({'enabled': false}), isNull);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(tools().moving, 'move');
      expect(tools().movingFor, 'mcp');
      expect(await server.llm.agent.hear('止まれ'), isNull); // stops it, and is not answered
      expect((await going).reason, ToolReason.stopped);
      expect(tools().movingFor, isNull);

      server.llm.config.enabled = true;
      r.sent.clear();
      going = tools().call('move', {'distance_m': 1}, caller: 'agent');
      await until(() => r.sent.isNotEmpty);
      expect(await server.llm.change({'enabled': false}), isNull);
      expect((await going).reason, ToolReason.turnedOff);
    });

    test('a servo goes in small steps', () async {
      final r = await robot(server);
      final res = await call('move_servo', {'joint': 'neck', 'angle_deg': 15});
      expect(res.ok, isTrue);
      await until(() => r.servo.length >= 5);
      final deg = [for (final m in r.servo) ((m['points'] as List).first['positions'] as List).first * 57.29578];
      expect(deg.last, closeTo(15, 0.01));
      expect(deg.first, closeTo(3, 0.01));
      await r.close();
    });
  });

  group('extensions', () {
    test('a moving tool runs one at a time, and stop sends /tools/cancel', () async {
      final e = await ext(server);
      e.send(pub('/tools/list', {'tools': [
          {'name': 'go_to', 'description': 'd', 'moves': true},
        ]}));
      await until(() => e.inbox.any((f) => f['topic'] == '/tools/status'));
      e.inbox.clear();
      expect(await names(), containsAll(['go_to', 'stop']));
      final going = call('go_to');
      await until(() => e.inbox.any((f) => f['topic'] == '/tools/call'));
      final id = data(e.inbox.firstWhere((f) => f['topic'] == '/tools/call'))['id'];
      expect(tools().moving, 'go_to');
      expect((await call('stop')).ok, isTrue);
      expect((await going).reason, ToolReason.stopped);
      await until(() => e.inbox.any((f) => f['topic'] == '/tools/cancel'));
      expect(data(e.inbox.firstWhere((f) => f['topic'] == '/tools/cancel')), {'id': id, 'reason': 'stopped'});
      expect(tools().moving, isNull);
      await e.close();
    });
  });

  group('the conversation', () {
    Agent agent(LlmClient llm) {
      server.llm.config
        ..enabled = true
        ..kind = 'openai'
        ..url = 'http://x/v1'
        ..model = 'm';
      return Agent(tools: tools(), config: () => server.llm.config, log: (_) {}, makeClient: (_) => llm);
    }

    test('a stop word stops at once and ends the exchange; what was waiting is dropped', () async {
      final r = await robot(server);
      final llm = Scripted([callTool('move', {'distance_m': 1}), LlmReply('もう一回', [])]);
      final a = agent(llm);
      final first = a.hear('前に進んで');
      await until(() => r.sent.isNotEmpty);
      final waiting = a.hear('そのあと右を向いて');
      final sw = Stopwatch()..start();
      await a.hear('止まって');
      await until(() => r.still);
      expect(sw.elapsedMilliseconds, lessThan(300));
      final reply = (await first)!;
      expect(reply.error, ToolReason.stopped);
      expect(reply.text, server.llm.config.stoppedLine);
      expect((await waiting)!.error, ToolReason.stopped);
      expect(llm.histories, hasLength(1)); // not asked again
      expect(llm.systems.first, contains(LlmConfig.motionRules['ja']!));
      await r.close();
    });

    test('turned off while it thinks, it goes no further', () async {
      final r = await robot(server);
      final llm = Scripted([callTool('move', {'distance_m': 1})]);
      final a = agent(llm);
      llm.onAsked = () => server.llm.config.enabled = false;
      final reply = (await a.hear('前に進んで', speak: false))!;
      expect((reply.ok, reply.error), (false, 'the LLM is off'));
      expect(r.sent, isEmpty);
      await r.close();
    });

    test('with nothing going on, a stop word is an ordinary utterance', () async {
      final llm = Scripted([LlmReply('止まっているよ', [])]);
      expect((await agent(llm).hear('止まって'))!.text, '止まっているよ');
    });

    test('without motion allowed, the rules are not sent', () async {
      server.llm.tools.permissions.allowMotion = false;
      final llm = Scripted([LlmReply('やあ', [])]);
      await agent(llm).hear('やあ');
      expect(llm.systems.single, server.llm.config.prompt);
    });

    Future<TestWs> appWithCamera() async {
      final a = await app(server);
      Timer.periodic(const Duration(milliseconds: 10), (t) {
        if (a.closed.isCompleted) return t.cancel();
        final i = a.inbox.indexWhere((f) => f['topic'] == '/camera/snapshot');
        if (i < 0) return;
        final id = data(a.inbox.removeAt(i))['id'];
        a.send(pub('/camera/snapshot/result', {'id': id, 'status': 'succeeded', 'mime': 'image/jpeg', 'data': 'QUJD'}));
      });
      return a;
    }

    test('look gives the picture to this exchange only, and to nobody else', () async {
      final a = await appWithCamera();
      final w = await web(server);
      expect(await names(), isNot(contains('look')));
      expect((await call('look')).reason, ToolReason.cameraNotAllowed);
      server.llm.tools.permissions.allowCamera = true;
      final llm = Scripted([callTool('look'), LlmReply('ねこ', []), LlmReply('うん', [])]);
      final ag = agent(llm);
      expect((await ag.hear('何が見える？', speak: false))!.text, 'ねこ');
      expect(llm.offered.first, contains('look'));
      expect(llm.systems.first, contains(LlmConfig.cameraRules['ja']!));
      expect(llm.histories[1].last.image!.data, 'QUJD');
      await ag.hear('かわいい？', speak: false);
      expect(llm.histories[2].any((m) => m.image != null), isFalse);
      expect(topics(await w.drain()), isNot(contains('/camera/snapshot/result')));
      await w.close();
      await a.close();
    });

    test('an LLM that cannot see is asked again without the picture', () async {
      final a = await appWithCamera();
      server.llm.tools.permissions.allowCamera = true;
      final llm = Scripted([callTool('look'), LlmError('HTTP 400: no images', status: 400), LlmReply('見えないみたい', [])]);
      expect((await agent(llm).hear('何が見える？', speak: false))!.text, '見えないみたい');
      expect(llm.histories.last.last.text, contains('could not be given the picture'));
      await a.close();
    });
  });

  test('how each API gets a picture', () {
    final h = [
      LlmMessage.user('見て'),
      LlmMessage.assistant('', [ToolCall('a', 'look', {}), ToolCall('b', 'get_status', {})]),
      LlmMessage.tool('a', 'look', 'photo', image: ToolImage('image/jpeg', 'QUJD')),
      LlmMessage.tool('b', 'get_status', '{}'),
    ];
    final o = OpenAiCompatible.messages('', h);
    expect([for (final m in o) m['role']], ['user', 'assistant', 'tool', 'tool', 'user']);
    expect((o.last['content'] as List).last['image_url']['url'], 'data:image/jpeg;base64,QUJD');
    final c = ClaudeMessages.messages(h);
    expect([for (final m in c) m['role']], ['user', 'assistant', 'user']);
    expect((c.last['content'] as List).first['content'][1], {
      'type': 'image',
      'source': {'type': 'base64', 'media_type': 'image/jpeg', 'data': 'QUJD'}
    });
  });

  test('get_status tells the parts from what they send', () async {
    final r = await robot(server);
    Future<Map> status() async => jsonDecode((await call('get_status')).text) as Map;
    // it has not said where its REST API is (or has no /status): told from what it sends
    var parts = (await status())['parts'] as Map;
    expect(parts['servo_driver'], startsWith('unknown'));
    expect(parts['distance_sensors'], startsWith('none'));
    expect(parts['encoder_left'], contains('has not counted'));
    r.c.send(pub('/scan', {'angle_min': 0.0, 'angle_increment': 0.1, 'ranges': [1.0]}));
    r.c.send(pub('/joint_states', wheelsAt(0, 0.05)));
    await until(() => server.llm.tools.senses.scanning);
    await Future<void>.delayed(const Duration(milliseconds: 30));
    parts = (await status())['parts'] as Map;
    expect(parts['distance_sensor lidar'], 'sending');
    expect(parts['encoder_left'], contains('has not counted'));
    expect(parts['encoder_right'], 'counting');
    // it does not measure its wheels any more: it tells of no wheel joints, so there are none to tell of
    describe(r.c, config(drive: 'off'));
    await until(() => server.llm.tools.motion.driveMode == 'off');
    parts = (await status())['parts'] as Map;
    expect(parts.keys.where((k) => k.startsWith('encoder_')), isEmpty);
    await r.close();
  });

  test('a distance sensor it said it has, in words', () async {
    final r = await robot(server, cfg: {...config(), 'modes': {'lidar': true}, 'lidar': {'frame_id': 'laser'}});
    Future<Map> parts() async => (jsonDecode((await call('get_status')).text) as Map)['parts'] as Map;
    expect((await parts())['distance_sensor laser'], 'nothing comes from it');
    r.c.send(pub('/scan', {'header': {'frame_id': 'laser'}, 'angle_min': 0.0, 'angle_increment': 0.1, 'ranges': [1.0]}));
    await until(() => server.llm.tools.senses.scanning);
    expect((await parts())['distance_sensor laser'], 'sending');
    await r.close();
  });

  test('get_status tells which parts answer', () async {
    final http = await HttpServer.bind('127.0.0.1', 0);
    http.listen((req) {
      req.response.write(jsonEncode({
        'servo_driver': true,
        'lidar': false,
        'encoders': {'left': true, 'right': null},
        'modes': {'encoder_drive': true, 'lidar': true},
      }));
      req.response.close();
    });
    final r = await robot(server);
    Future<Map> status() async => jsonDecode((await call('get_status')).text) as Map;
    r.c.send(hello('mine', port: http.port));
    await until(() => server.deviceUrl('mine') != null);
    final s = await status();
    expect(s['parts']['servo_driver'], 'answers');
    expect(s['parts']['encoder_left'], 'counting');
    expect(s['parts']['encoder_right'], contains('has not counted'));
    expect(s['drive'], 'encoder');
    expect(s['servos_deg'], {'neck': 0});
    await r.close();
    await http.close(force: true);
  });
}
