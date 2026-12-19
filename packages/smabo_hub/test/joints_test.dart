import 'dart:convert';

import 'package:smabo_hub/smabo_hub.dart';
import 'package:test/test.dart';

import 'helpers.dart';

Map<String, dynamic> esp32Config({double max = 45, bool servos = true}) => {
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
        if (f['topic'] == '/joints') jsonDecode((f['msg'] as Map)['data'] as String) as Map
    ];

void main() {
  test('from the ESP32\'s settings: rad, and only what moving a joint needs', () {
    final j = JointList.fromEsp32(esp32Config()).toJson();
    expect(j['on'], true);
    final [neck, spare] = (j['joints'] as List).cast<Map>();
    expect(neck, {
      'name': 'neck',
      'type': 'revolute',
      'min': closeTo(-0.785398, 1e-6),
      'max': closeTo(0.785398, 1e-6),
      'home': closeTo(0.174533, 1e-6),
      'last': closeTo(0.087266, 1e-6),
      'max_speed': closeTo(2.094395, 1e-6),
      'enabled': true,
      'reads_position': false,
    });
    expect(spare, {
      'name': 'spare',
      'type': 'revolute',
      'min': closeTo(-1.570796, 1e-6),
      'max': closeTo(1.570796, 1e-6),
      'enabled': false,
      'reads_position': false,
    });
    expect(JointList.fromEsp32(esp32Config(servos: false)).on, false);
    expect(JointList.fromEsp32(const {}).joints, isEmpty);
  });

  test('a servo of the ESP32 that tells its angle', () {
    final js = JointList.fromEsp32(const {
      'servos': {
        'joints': {'bus': {'driver': 'bus', 'id': 7, 'reads_position': true}, 'rc': {'channel': 3}}
      }
    }).joints;
    expect([for (final j in js) j.readsPosition], [true, false]);
  });

  test('every whole degree survives the way through radians', () {
    for (var d = -180; d <= 180; d++) {
      final j = JointList.fromEsp32({
        'servos': {
          'joints': {'a': {'min_angle': d, 'max_angle': d}}
        }
      }).joints.single;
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

  group('the hub', () {
    late Hub hub;
    setUp(() async => hub = await startHub());
    tearDown(() => hub.stop());

    test('sends the list when it changes and to whoever joins later', () async {
      final w = await web(hub), a = await app(hub), x = await ext(hub), e = await esp32(hub);
      await w.drain();
      a.inbox.clear();
      x.inbox.clear();
      void config(Map c) => e.send(pub('/esp32/config', {'data': jsonEncode(c)}));
      config(esp32Config());
      config(esp32Config()); // the same: not sent again
      expect(lists(await w.drain()), hasLength(1));
      expect(lists(a.inbox), hasLength(1));
      expect(lists(x.inbox), hasLength(1));
      config(esp32Config(max: 30));
      expect((lists(await w.drain()).single['joints'] as List).first['max'], closeTo(0.523599, 1e-6));

      final late_ = await web(hub), lateExt = await ext(hub);
      expect(lists(await late_.drain()), hasLength(1));
      expect(lists(lateExt.inbox), hasLength(1));

      await e.close();
      final after = await web(hub);
      expect(lists(await after.drain()), isEmpty); // nothing to move
    });

    test('a device\'s own list and the ESP32\'s settings make one list', () async {
      final w = await web(hub), arm = await esp32(hub), e = await esp32(hub);
      await w.drain();
      arm.send(pub('/esp32/joints', {'data': jsonEncode(own)}));
      expect((lists(await w.drain()).single['joints'] as List).first['name'], 'j1');
      e.send(pub('/esp32/config', {'data': jsonEncode(esp32Config())}));
      expect((lists(await w.drain()).single['joints'] as List).map((j) => j['name']), containsAll(['j1', 'neck']));
      expect(hub.llm.tools.motion.servoAngles.keys, containsAll(['j1', 'neck']));
    });

    test('a joint that says where it is: the tool tells where it got to', () async {
      hub.llm.tools.permissions.allowMotion = true;
      final arm = await esp32(hub);
      arm.send(pub('/esp32/joints', {'data': jsonEncode(own)}));
      arm.send(pub('/esp32/joint_states', {'name': ['j1'], 'position': [0.0]}));
      await arm.drain();
      Future<ToolResult> move() => hub.llm.tools.call('move_servo', {'joint': 'j1', 'angle_deg': 6}, caller: 'test');

      final stuck = await move();
      expect((stuck.ok, stuck.reason), (false, ToolReason.jointNotThere));
      expect(stuck.content, contains('j1 is at 0 degrees'));

      final going = move();
      arm.send(pub('/esp32/joint_states', {'name': ['j1'], 'position': [0.1]}));
      final there = await going;
      expect((there.ok, there.content), (true, 'j1 is at 6 degrees'));
    });
  });
}
