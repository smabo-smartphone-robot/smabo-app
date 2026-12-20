import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:smabo_hub/smabo_hub.dart';
import 'package:test/test.dart';

import 'helpers.dart';

Map<String, dynamic> esp32Config({double separation = 0.2}) => {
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

/// A base that is not an ESP32 with two wheels: it says what it can do on
/// `/mobile_robot_info` and where it is on `/odom`, and goes sideways down the y axis.
class OwnBase {
  OwnBase(this.c, {this.reports = true}) {
    c.send(pub('/esp32/mobile_robot_info', {'enabled': true, 'measured': true, 'max_linear': 0.1, 'max_angular': 0.8}));
    _timer = Timer.periodic(const Duration(milliseconds: 20), (_) {
      for (final f in c.inbox.where((f) => f['topic'] == '/cmd_vel')) {
        v = ((f['msg']['linear'] as Map)['x'] as num).toDouble();
        w = ((f['msg']['angular'] as Map)['z'] as num).toDouble();
        fastest = math.max(fastest, v.abs());
      }
      c.inbox.clear();
      yaw += w * 0.02;
      x += v * 0.02 * math.cos(yaw);
      y += v * 0.02 * math.sin(yaw);
      if (reports) c.send(pub('/esp32/odom', odomAt(x, y, yaw)));
    });
  }
  final TestWs c;
  final bool reports;
  late final Timer _timer;
  double x = 1, y = 2, yaw = math.pi / 2, v = 0, w = 0, fastest = 0;
  void stop() => _timer.cancel();
}

void main() {
  test('from the ESP32\'s settings: only what driving needs', () {
    expect(MobileRobot.fromEsp32(esp32Config()).toJson(), {
      'enabled': true,
      'measured': true,
      'max_linear': 0.3,
      'max_angular': 1.5,
      'wheel_separation': 0.2,
      'wheel_radius': 0.03,
      'odom_frame': 'odom',
      'base_frame': 'base_link',
      'covariance': {'pose_xx': 0.01},
    });
    expect(MobileRobot.fromEsp32({'modes': {'dc_drive': true}}).toJson(), {'enabled': true, 'measured': false});
    expect(MobileRobot.fromEsp32(const {}).enabled, false);
    final b = MobileRobot.fromEsp32(esp32Config());
    expect(MobileRobot.parse(b.toJson())!.toJson(), b.toJson());
    expect(MobileRobot.parse(const {}), null);
  });

  group('the hub', () {
    late Hub hub;
    setUp(() async {
      hub = await startHub();
      hub.llm.tools.permissions.allowMotion = true;
    });
    tearDown(() => hub.stop());
    Future<ToolResult> call(String tool, Map<String, dynamic> args) => hub.llm.tools.call(tool, args, caller: 'test');

    test('sends it when it changes and to whoever joins later; not to the app', () async {
      final w = await web(hub), a = await app(hub), x = await ext(hub), e = await esp32(hub);
      await w.drain();
      a.inbox.clear();
      x.inbox.clear();
      e.send(pub('/esp32/config', {'data': jsonEncode(esp32Config())}));
      e.send(pub('/esp32/config', {'data': jsonEncode(esp32Config())}));
      expect(sent('/mobile_robot_info', await w.drain()), hasLength(1));
      expect(sent('/mobile_robot_info', x.inbox), hasLength(1));
      expect(sent('/mobile_robot_info', a.inbox), isEmpty);
      e.send(pub('/esp32/config', {'data': jsonEncode(esp32Config(separation: 0.16))}));
      expect(sent('/mobile_robot_info', await w.drain()).single['wheel_separation'], 0.16);
      final joined = await ext(hub);
      expect(sent('/mobile_robot_info', await joined.drain()), hasLength(1));
      await e.close();
      final after = await ext(hub);
      expect(sent('/mobile_robot_info', await after.drain()), isEmpty);
    });

    test('a base that tells its own position: passed on, and nothing is worked out from /wheel_vels', () async {
      final w = await web(hub), x = await ext(hub), e = await esp32(hub);
      await w.drain();
      e.send(pub('/esp32/odom', odomAt(1.5, -2, 0.5)));
      e.send(pub('/esp32/wheel_vels', {'left': 0.1, 'right': 0.1, 'dt': 0.1}));
      final got = await w.drain();
      expect(topics(got).where((t) => t == '/odom'), hasLength(1));
      expect(got.firstWhere((f) => f['topic'] == '/odom')['msg'], odomAt(1.5, -2, 0.5));
      expect(topics(x.inbox), contains('/odom'));
      final status = jsonDecode((await call('get_status', {})).text) as Map;
      expect(status['odometry'], {'x_m': 1.5, 'y_m': -2.0, 'theta_rad': 0.5});
      expect(status['parts'].keys, ['lidar']); // no encoders or servo board to tell about
    });

    test('the LLM drives such a base by its own position and within its limits', () async {
      final b = OwnBase(await esp32(hub));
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

    test('a base said to be measured that tells nothing: stopped', () async {
      final b = OwnBase(await esp32(hub), reports: false);
      await b.c.drain();
      expect((await call('move', {'distance_m': 0.5})).reason, ToolReason.noWheelFeedback);
      b.stop();
    });
  });
}
