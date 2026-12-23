import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:smabo_server/smabo_server.dart';
import 'package:test/test.dart';

import 'mcu_info.dart';
import 'helpers.dart';

Map<String, dynamic> mcuConfig({double separation = 0.2}) => {
      'modes': {'encoder_drive': true, 'dc_drive': false},
      'dc': {'pins': {'pwma': 32}, 'max_linear': 0.3, 'max_angular': 1.5, 'wheel_separation': separation, 'wheel_radius': 0.03},
      'encoder': {'ppr': 8, 'odom_frame': 'odom', 'base_frame': 'base_link', 'covariance': {'pose_xx': 0.01}},
    };

/// The data of the [topic] messages among [frames].
List<Map> sent(String topic, List<Map<String, dynamic>> frames) => [
      for (final f in frames)
        if (f['topic'] == topic) f['msg'] as Map
    ];

Map<String, dynamic> odomAt(double x, double y, double yaw) => {
      'header': {'frame_id': 'odom'},
      'child_frame_id': 'base_link',
      'pose': {
        'pose': {
          'position': {'x': x, 'y': y, 'z': 0.0},
          'orientation': {'x': 0.0, 'y': 0.0, 'z': math.sin(yaw / 2), 'w': math.cos(yaw / 2)},
        }
      },
      'twist': {'twist': {'linear': {'x': 0.0}, 'angular': {'z': 0.0}}},
    };

/// A base that is not a microcontroller with two wheels: it says what it can do on
/// `/mobile_robot_info` and where it is on `/odom`, and goes sideways down the y axis.
class OwnBase {
  OwnBase(this.c, {this.reports = true, double? maxLateral}) {
    c.send(pub('/mobile_robot_info', {
      'enabled': true, 'measured': true, 'max_linear': 0.1, 'max_angular': 0.8, //
      if (maxLateral != null) 'max_lateral': maxLateral,
    }));
    _timer = Timer.periodic(const Duration(milliseconds: 20), (_) {
      for (final f in c.inbox.where((f) => f['topic'] == '/cmd_vel')) {
        v = ((f['msg']['linear'] as Map)['x'] as num).toDouble();
        vy = ((f['msg']['linear'] as Map)['y'] as num).toDouble();
        w = ((f['msg']['angular'] as Map)['z'] as num).toDouble();
        fastest = math.max(fastest, math.max(v.abs(), vy.abs()));
      }
      c.inbox.clear();
      yaw += w * 0.02;
      x += (v * math.cos(yaw) - vy * math.sin(yaw)) * 0.02;
      y += (v * math.sin(yaw) + vy * math.cos(yaw)) * 0.02;
      if (reports) c.send(pub('/odom', odomAt(x, y, yaw)));
    });
  }
  final TestWs c;
  final bool reports;
  late final Timer _timer;
  double x = 1, y = 2, yaw = math.pi / 2, v = 0, vy = 0, w = 0, fastest = 0;
  void stop() => _timer.cancel();
}

void main() {
  test('what a device says, and back', () {
    final b = MobileRobot.parse(mobileInfo(mcuConfig()))!;
    expect((b.enabled, b.measured, b.maxLinear, b.wheelSeparation), (true, true, 0.3, 0.2));
    expect(MobileRobot.parse(b.toJson())!.toJson(), b.toJson());
    expect(MobileRobot.parse(const {}), null);
  });

  group('the server', () {
    late Server server;
    setUp(() async {
      server = await startServer();
      server.llm.tools.permissions.allowMotion = true;
    });
    tearDown(() => server.stop());
    Future<ToolResult> call(String tool, Map<String, dynamic> args) => server.llm.tools.call(tool, args, caller: 'test');

    test('sends it when it changes and to whoever joins later; not to the app', () async {
      final w = await web(server), a = await app(server), x = await ext(server), e = await mcu(server);
      await w.drain();
      a.inbox.clear();
      x.inbox.clear();
      describe(e, mcuConfig());
      describe(e, mcuConfig());
      expect(sent('/mobile_robot_info', await w.drain()), hasLength(1));
      expect(sent('/mobile_robot_info', x.inbox), hasLength(1));
      expect(sent('/mobile_robot_info', a.inbox), isEmpty);
      describe(e, mcuConfig(separation: 0.16));
      expect(sent('/mobile_robot_info', await w.drain()).single['wheel_separation'], 0.16);
      final joined = await ext(server);
      expect(sent('/mobile_robot_info', await joined.drain()), hasLength(1));
      await e.close();
      final after = await ext(server);
      expect(sent('/mobile_robot_info', await after.drain()), isEmpty);
    });

    test('a base that tells its own position: passed on, and nothing is worked out from /wheel_vels', () async {
      final w = await web(server), x = await ext(server), e = await mcu(server);
      await w.drain();
      e.send(pub('/mobile_robot_info', {'enabled': true, 'measured': true}));
      e.send(pub('/odom', odomAt(1.5, -2, 0.5)));
      e.send(pub('/wheel_vels', {'left': 0.1, 'right': 0.1, 'dt': 0.1}));
      final got = await w.drain();
      expect(topics(got).where((t) => t == '/odom'), hasLength(1));
      expect(got.firstWhere((f) => f['topic'] == '/odom')['msg'], odomAt(1.5, -2, 0.5));
      expect(topics(x.inbox), contains('/odom'));
      final status = jsonDecode((await call('get_status', {})).text) as Map;
      expect(status['odometry'], {'x_m': 1.5, 'y_m': -2.0, 'theta_rad': 0.5});
      expect(status['parts'].keys, ['distance_sensors']); // no encoders or servo board to tell about
    });

    test('the LLM drives such a base by its own position and within its limits', () async {
      final b = OwnBase(await mcu(server));
      await b.c.drain();
      final moved = await call('move', {'distance_m': 0.12});
      expect(moved.ok, true);
      expect(moved.content, contains('measured by the robot'));
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(b.v, 0);
      expect(b.y, closeTo(2.12, 0.02));
      expect(b.x, closeTo(1, 0.001));
      expect(b.fastest, 0.1);
      expect((await call('turn', {'angle_deg': -45})).ok, true);
      expect(b.yaw, closeTo(math.pi / 4, 0.06));
      b.stop();
    });

    test('move_sideways: offered only to a base that tells max_lateral; it goes to the side within that', () async {
      Future<List<String>> names() async => [for (final t in await server.llm.tools.list()) t.name];
      final plain = OwnBase(await mcu(server));
      await plain.c.drain();
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(await names(), isNot(contains('move_sideways')));
      expect((await call('move_sideways', {'distance_m': 0.1})).ok, false);
      plain.stop();
      await plain.c.close();
      await Future<void>.delayed(const Duration(milliseconds: 40));

      final b = OwnBase(await mcu(server), maxLateral: 0.05);
      await b.c.drain();
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(await names(), contains('move_sideways'));
      final moved = await call('move_sideways', {'distance_m': 0.06});
      expect(moved.ok, true, reason: moved.content);
      expect(moved.content, contains('to the left'));
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(b.vy, 0);
      expect(b.x, closeTo(0.94, 0.02)); // facing +y, its left is -x
      expect(b.y, closeTo(2, 0.005));
      expect(b.yaw, closeTo(math.pi / 2, 0.001));
      expect(b.fastest, 0.05);
      b.stop();
    });

    test('a base said to be measured that tells nothing: stopped', () async {
      final b = OwnBase(await mcu(server), reports: false);
      await b.c.drain();
      expect((await call('move', {'distance_m': 0.5})).reason, ToolReason.noWheelFeedback);
      b.stop();
    });
  });
}
