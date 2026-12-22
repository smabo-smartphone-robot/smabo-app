import 'dart:math' as math;

import 'package:smabo_server/smabo_server.dart';
import 'package:test/test.dart';

import 'mcu_info.dart';
import 'helpers.dart';

Map<String, dynamic> mcuConfig({double max = 45, bool servos = true}) => {
      'modes': {'servos': servos},
      'servos': {
        'joints': {
          'neck': {'channel': 3, 'min_us': 500, 'min_angle': -45, 'max_angle': max, 'init_angle': 10, 'max_speed': 120, 'last_angle': 5},
          'spare': {'max_speed': 0, 'enabled': false},
        }
      },
    };

final own = {
  'joints': [
    {'name': 'j1', 'type': 'revolute', 'min': -3.0, 'max': 3.0, 'reads_position': true},
    {'name': 'lift', 'type': 'prismatic', 'min': 0, 'max': 0.2},
    {'name': 'broken'},
  ]
};

/// The lists of joints among [frames].
List<Map> lists(List<Map<String, dynamic>> frames) => [
      for (final f in frames)
        if (f['topic'] == '/joint_info') f['msg'] as Map
    ];

void main() {
  test('every whole degree survives the way through radians', () {
    for (var d = -180; d <= 180; d++) {
      final rad = d * math.pi / 180;
      final j = Joint('a', min: rad, max: rad);
      expect((j.minDeg, j.maxDeg), (d.toDouble(), d.toDouble()));
    }
  });

  test('a device\'s own list: what cannot be used is left out', () {
    final l = JointList.parse(own)!;
    expect([for (final j in l.joints) j.name], ['j1', 'lift']);
    expect(l.joints[0].readsPosition, true);
    expect(l.joints[1].revolute, false);
    expect(JointList.parse(const {}), null);
  });

  group('the server', () {
    late Server server;
    setUp(() async => server = await startServer());
    tearDown(() => server.stop());

    test('sends the list when it changes and to whoever joins later', () async {
      final w = await web(server), a = await app(server), x = await ext(server), e = await mcu(server);
      await w.drain();
      a.inbox.clear();
      x.inbox.clear();
      void config(Map c) => e.send(pub('/joint_info', jointInfo(c)));
      config(mcuConfig());
      config(mcuConfig()); // the same: not sent again
      expect(lists(await w.drain()), hasLength(1));
      expect(lists(a.inbox), hasLength(1));
      expect(lists(x.inbox), hasLength(1));
      config(mcuConfig(max: 30));
      expect((lists(await w.drain()).single['joints'] as List).first['max'], closeTo(0.523599, 1e-6));

      final late_ = await web(server), lateExt = await ext(server);
      expect(lists(await late_.drain()), hasLength(1));
      expect(lists(lateExt.inbox), hasLength(1));

      await e.close();
      final after = await web(server);
      expect(lists(await after.drain()), isEmpty); // nothing to move
    });

    test('two devices make one list', () async {
      final w = await web(server), arm = await mcu(server), e = await mcu(server);
      await w.drain();
      arm.send(pub('/joint_info', own));
      expect((lists(await w.drain()).single['joints'] as List).first['name'], 'j1');
      describe(e, mcuConfig());
      expect((lists(await w.drain()).single['joints'] as List).map((j) => j['name']), containsAll(['j1', 'neck']));
      expect(server.llm.tools.motion.servoAngles.keys, containsAll(['j1', 'neck']));
    });

    test('a joint that says where it is: the tool tells where it got to', () async {
      server.llm.tools.permissions.allowMotion = true;
      final arm = await mcu(server);
      arm.send(pub('/joint_info', own));
      arm.send(pub('/joint_states', {'name': ['j1'], 'position': [0.0]}));
      await arm.drain();
      Future<ToolResult> move() => server.llm.tools.call('move_servo', {'joint': 'j1', 'angle_deg': 6}, caller: 'test');

      final stuck = await move();
      expect((stuck.ok, stuck.reason), (false, ToolReason.jointNotThere));
      expect(stuck.content, contains('j1 is at 0 degrees'));

      final going = move();
      arm.send(pub('/joint_states', {'name': ['j1'], 'position': [0.1]}));
      final there = await going;
      expect((there.ok, there.content), (true, 'j1 is at 6 degrees'));
    });
  });
}
