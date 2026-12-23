import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:smabo_server/smabo_server.dart';
import 'package:test/test.dart';

import 'mcu_info.dart';
import 'helpers.dart';

/// One turn of a LiDAR: [at] gives the distance for an angle (deg, left positive).
Map<String, dynamic> scan(num Function(int deg) at, {bool clockwise = false}) => {
      'header': {'frame_id': 'laser'},
      'angle_min': 0.0,
      'angle_increment': (clockwise ? -1 : 1) * math.pi / 180,
      'range_min': 0.05,
      'range_max': 12.0,
      'ranges': [for (var i = 0; i < 360; i++) at(clockwise ? (360 - i) % 360 : i)],
    };

/// A wall [x] m ahead of (below 0: behind) the LiDAR; nothing elsewhere.
Map<String, dynamic> wall(double x, {bool clockwise = false}) => scan((d) {
      final c = math.cos(d * math.pi / 180) * x.sign;
      return c > 0.2 ? x.abs() / c : 0;
    }, clockwise: clockwise);

Map<String, dynamic> range(String name, num? r, {num max = 2, num fov = 0}) =>
    {'header': {'frame_id': name}, 'field_of_view': fov, 'min_range': 0.0, 'max_range': max, 'range': r};

Map<String, dynamic> config({bool lidar = false, Map sensors = const {}}) => {
      'modes': {'encoder_drive': true, 'lidar': lidar},
      'dc': {'wheel_separation': 0.13, 'max_linear': 0.3, 'max_angular': 1.5},
      'lidar': {'frame_id': 'laser'},
      'sensors': sensors,
    };

/// An smabo-mcu that drives as told; [tell] says what its sensors send when it has
/// gone that far.
class Robot {
  Robot(this.c, this.tell) {
    _timer = Timer.periodic(const Duration(milliseconds: 25), (_) {
      for (final f in c.inbox.where((f) => f['topic'] == '/cmd_vel')) {
        v = ((f['msg']['linear'] as Map)['x'] as num).toDouble();
        w = ((f['msg']['angular'] as Map)['z'] as num).toDouble();
      }
      c.inbox.clear();
      x += v * 0.025;
      turned += w * 0.025;
      final side = w * 0.13 / 2;
      c.send(pub('/odom', odomAt(x, 0, turned)));
      c.send(pub('/joint_states', wheelsAt(v - side, v + side)));
      tell(x).forEach((topic, msg) => c.send(pub(topic, msg)));
    });
  }
  final TestWs c;
  Map<String, Map<String, dynamic>> Function(double x) tell;
  late final Timer _timer;
  double v = 0, w = 0, x = 0, turned = 0;
  void stop() => _timer.cancel();
}

void main() {
  group('the way ahead', () {
    late Duration now;
    late Obstacles o;
    const dev = 'device';
    setUp(() {
      now = Duration.zero;
      o = Obstacles(clock: () => now);
    });

    test('from a LiDAR: the room from the edge, in front and behind, whichever way it turns', () {
      for (final cw in [false, true]) {
        o.onScan(dev, wall(0.5, clockwise: cw));
        expect(o.look(forward: true).room, closeTo(0.43, 0.001));
        final back = o.look(forward: false);
        expect(back.room, isNull);
        expect(back.by, {'laser'});
        o.onScan(dev, wall(-0.5, clockwise: cw));
        expect(o.look(forward: false).room, closeTo(0.425, 0.001));
      }
    });

    test('sideways: the strip to the left or right, from the side edge', () {
      o.onScan(dev, scan((d) => d == 90 ? 0.4 : 0)); // straight to the left
      final left = o.lookToward(Toward.left);
      expect(left.room, closeTo(0.4 - BodySize.smabo.left, 0.001));
      expect(left.by, {'laser'});
      expect(o.lookToward(Toward.right).room, isNull);
      expect(o.look(forward: true).room, isNull);
      o.onScan(dev, scan((d) => d == 270 ? 0.3 : 0)); // to the right
      expect(o.lookToward(Toward.right).room, closeTo(0.3 - BodySize.smabo.right, 0.001));
      o.onScan(dev, scan((d) => d == 10 ? 0.5 : 0)); // ahead: not beside the robot
      expect(o.lookToward(Toward.left).room, isNull);
    });

    test('only what is in the strip it drives over', () {
      o.onScan(dev, scan((d) => d == 45 ? 0.3 : 0)); // y = 0.21: beside the way
      expect(o.look(forward: true).room, isNull);
      o.onScan(dev, scan((d) => d == 15 ? 0.3 : 0)); // y = 0.078
      expect(o.look(forward: true).room, closeTo(0.3 * math.cos(math.pi / 12) - 0.07, 0.001));
    });

    test('an old scan, one with no returns at all and a malformed one do not say the way is free', () {
      o.onScan(dev, scan((_) => 0));
      expect(o.look(forward: true).by, isEmpty);
      o.onScan(dev, {'ranges': 'x'});
      expect(o.look(forward: true).by, isEmpty);
      o.onScan(dev, wall(0.5));
      now += const Duration(seconds: 1);
      expect(o.look(forward: true).by, isEmpty);
    });

    test('from any distance sensor: where it sits counts', () {
      o.onMounts({
        dev: [const Mount('front', x: 0.06), const Mount('rear', x: -0.07, yaw: math.pi), const Mount('side', yaw: math.pi / 2)]
      });
      o.onRange(dev, range('front', 0.3));
      o.onRange(dev, range('rear', 0.2));
      o.onRange(dev, range('side', 0.01));
      final ahead = o.look(forward: true);
      expect(ahead.room, closeTo(0.29, 0.001));
      expect(ahead.nearest, 'front');
      expect(ahead.by, {'front'});
      expect(o.look(forward: false).room, closeTo(0.195, 0.001));
      expect(o.readings, {'front': 0.3, 'rear': 0.2, 'side': 0.01});
    });

    test('0 is touched, null or max_range is nothing there, nonsense is dropped', () {
      o.onRange(dev, range('bumper', 0, max: 0.01));
      expect(o.look(forward: true).room, lessThanOrEqualTo(0));
      o.onRange(dev, range('bumper', 0.01, max: 0.01));
      expect(o.look(forward: true).room, isNull);
      expect(o.look(forward: true).by, {'bumper'});
      expect(o.readings, {'bumper': null});
      o.onRange(dev, range('front', 0.3));
      o.onRange(dev, range('front', null)); // nothing in reach
      expect(o.readings, {'bumper': null, 'front': null});
      o.onRange(dev, {'header': {'frame_id': 'odd'}});
      o.onRange(dev, {'header': {'frame_id': 'odd'}, 'range': 'x'});
      expect(o.readings.containsKey('odd'), isFalse);
      o.onRange(dev, {'range': 1});
      o.onDeviceGone(dev);
      expect(o.look(forward: true).by, isEmpty);
    });

    test('all around, for a turn: between the circle the corners sweep and the nearest thing', () {
      final reach = math.sqrt(0.075 * 0.075 + 0.08 * 0.08);
      o.onScan(dev, scan((d) => d == 90 ? 0.12 : 0)); // beside it, outside the body
      final w = o.lookAround();
      expect(w.room, closeTo(0.12 - reach, 0.001));
      expect(w.by, {'laser'});
      expect(o.look(forward: true).room, isNull); // not in the way going straight
      o.onScan(dev, scan((d) => d == 0 ? 0.05 : (d == 180 ? 0.5 : 0))); // on the body: its own parts
      expect(o.lookAround().room, closeTo(0.5 - reach, 0.001));
      o.onScan(dev, scan((_) => 0));
      expect(o.lookAround().by, isEmpty);
    });

    test('all around: a distance sensor counts whichever way it looks; touched is inside', () {
      o.onMounts({
        dev: [const Mount('side', y: 0.08, yaw: math.pi / 2)]
      });
      o.onRange(dev, range('side', 0.1));
      final w = o.lookAround();
      expect(w.room, closeTo(0.18 - math.sqrt(0.075 * 0.075 + 0.08 * 0.08), 0.001));
      expect(w.nearest, 'side');
      o.onRange(dev, range('side', 0));
      expect(o.lookAround().room, lessThan(0));
    });

    test('where the sensors sit, as a device says it', () {
      expect(Mount.parse({'sensors': [{'name': 'front', 'x': 0.07}, 1, {}]})!.single.x, 0.07);
      expect(Mount.parse({}), isNull);
    });
  });

  group('through the server', () {
    late Server server;
    setUp(() async {
      server = await startServer();
      server.llm.tools.permissions.allowMotion = true;
    });
    tearDown(() => server.stop());
    Future<ToolResult> call(String tool, Map<String, dynamic> args) => server.llm.tools.call(tool, args, caller: 'test');
    Future<Robot> robot(Map<String, Map<String, dynamic>> Function(double x) tell, {Map<String, dynamic>? cfg}) async {
      final c = await mcu(server);
      describe(c, cfg ?? config());
      final r = Robot(c, tell);
      await Future<void>.delayed(const Duration(milliseconds: 150));
      return r;
    }

    test('move stops before a wall the LiDAR sees', () async {
      final r = await robot((x) => {'/scan': wall(0.4 - x)}, cfg: config(lidar: true));
      final res = await call('move', {'distance_m': 1});
      expect(res.reason, ToolReason.obstacle);
      expect(res.text, contains('seen by laser'));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(r.v, 0);
      expect(0.4 - r.x - 0.07, inInclusiveRange(0.07, 0.11)); // the room left
      // away from it is free, and turning too
      expect((await call('move', {'distance_m': -0.05})).text, isNot(contains('no sensor')));
      r.stop();
    });

    test('and before what a sensor of the user\'s own sees', () async {
      final cfg = config(sensors: {
        'front': {'driver': 'mine', 'x': 0.07}
      });
      final r = await robot((x) => {'/range': range('front', 0.25 - x)}, cfg: cfg);
      expect((await call('move', {'distance_m': 0.05})).ok, isTrue);
      final res = await call('move', {'distance_m': 1});
      expect(res.reason, ToolReason.obstacle);
      expect(res.text, contains('seen by front'));
      final d = jsonDecode((await call('get_distances', {})).text) as Map;
      expect((d['sensors_m'] as Map).keys, ['front']);
      r.stop();
    });

    test('turn stops when something comes near enough for the corners to hit', () async {
      final reach = math.sqrt(0.075 * 0.075 + 0.08 * 0.08);
      final r = await robot((_) => {}, cfg: config(lidar: true));
      // a post 0.16 m from the middle, 60 degrees to the left of where it faces at first
      r.tell = (_) => {
            '/scan': scan((d) {
              final a = (60 - r.turned * 180 / math.pi).round() % 360;
              return d == a ? 0.16 : 0;
            })
          };
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect((await call('turn', {'angle_deg': 90})).ok, isTrue); // turning does not bring it nearer
      // something inside the circle stops it at once
      r.tell = (_) => {'/scan': scan((d) => d == 90 ? reach + 0.01 : 0)};
      await Future<void>.delayed(const Duration(milliseconds: 100));
      final res = await call('turn', {'angle_deg': 90});
      expect(res.reason, ToolReason.obstacle);
      expect(res.text, contains('seen by laser'));
      expect(r.w, 0);
      // far away is free
      r.tell = (_) => {'/scan': scan((d) => d == 90 ? 0.5 : 0)};
      await Future<void>.delayed(const Duration(milliseconds: 100));
      final ok = await call('turn', {'angle_deg': -20});
      expect(ok.ok, isTrue);
      expect(ok.text, isNot(contains('no sensor')));
      r.stop();
    });

    test('a sensor that falls silent on the way ends it', () async {
      final r = await robot((x) => x < 0.1 ? {'/range': range('front', 2)} : {});
      expect((await call('move', {'distance_m': 1})).reason, ToolReason.sensorSilent);
      r.stop();
    });

    test('without a sensor it drives as before and says nothing looked', () async {
      final r = await robot((_) => {});
      final res = await call('move', {'distance_m': 0.05});
      expect(res.ok, isTrue);
      expect(res.text, contains('no sensor looked for obstacles'));
      r.stop();
    });

    test('/sensor_info: to web and ext, also later; a device may tell its own; not to the app', () async {
      List<Map> sent(List<Map<String, dynamic>> frames) => [
            for (final f in frames)
              if (f['topic'] == '/sensor_info') f['msg'] as Map
          ];
      final w = await web(server), a = await app(server), e = await mcu(server);
      await w.drain();
      describe(e, config(lidar: true));
      describe(e, config(lidar: true));
      expect(sent(await w.drain()).single['sensors'], [
        {'name': 'laser', 'x': 0.0, 'y': 0.0, 'z': 0.0, 'yaw': 0.0, 'pitch': 0.0}
      ]);
      final pi = await mcu(server); // a computer with only a sensor
      pi.send(pub('/sensor_info', {'sensors': [{'name': 'door', 'x': 0.1}]}));
      pi.send(pub('/range', range('door', 0.5)));
      final got = await w.drain();
      expect([for (final s in sent(got).single['sensors'] as List) s['name']], ['laser', 'door']);
      expect(topics(got), contains('/range'));
      expect(server.llm.tools.obstacles.look(forward: true).room, closeTo(0.53, 0.001));
      final x = await ext(server);
      expect(sent(await x.drain()), hasLength(1));
      expect(sent(a.inbox), isEmpty);
      await pi.close();
      expect([for (final s in sent(await w.drain()).single['sensors'] as List) s['name']], ['laser']);
    });
  });
}
