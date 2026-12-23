// What a robot that is not smabo, or has more than smabo, tells the server, and
// what the server then does: a car-like base, joints moved by their speed, a
// sensor that looks down, more cameras, values of any sensor, batteries, the
// state of parts, and the emergency stop.
import 'dart:convert';
import 'dart:math' as math;

import 'package:smabo_server/smabo_server.dart';
import 'package:test/test.dart';

import 'helpers.dart';

List<Map> sent(String topic, List<Map<String, dynamic>> frames) => [
      for (final f in frames)
        if (f['topic'] == topic) f['msg'] as Map
    ];

void main() {
  test('a joint that turns round and round, moved by its speed: kept without a range', () {
    final j = Joint.parse({'name': 'table', 'type': 'continuous', 'command': 'velocity', 'max_speed': 3.0})!;
    expect((j.continuous, j.velocity, j.maxSpeed), (true, true, 3.0));
    expect(j.toJson(), {'name': 'table', 'type': 'continuous', 'command': 'velocity', 'max_speed': 3.0, 'enabled': true, 'reads_position': false});
    expect(Joint.parse({'name': 'x', 'type': 'revolute'}), null); // a revolute one still needs its range
  });

  test('a sensor that looks down: the floor is not in the way, a wall is, and how far is along the floor', () {
    final m = Mount('down', z: 0.05, pitch: math.pi / 6); // 5 cm up, 30 degrees down: the floor is 10 cm away
    expect(m.ahead(0.1), null);
    expect(m.ahead(0.06), closeTo(0.06 * math.cos(math.pi / 6), 1e-9));
    expect(m.ahead(0), 0); // touched, or no floor
    expect(const Mount('level').ahead(0.3), 0.3);
    final o = Obstacles();
    o.onMounts({'dev': [m]});
    o.onRange('dev', {'header': {'frame_id': 'down'}, 'range': 0.1, 'max_range': 2.0});
    expect(o.look(forward: true).room, null);
    o.onRange('dev', {'header': {'frame_id': 'down'}, 'range': 0.06, 'max_range': 2.0});
    expect(o.look(forward: true).room, closeTo(0.06 * math.cos(math.pi / 6) - 0.07, 1e-9));
  });

  group('the server', () {
    late Server server;
    setUp(() async {
      server = await startServer();
      server.llm.tools.permissions
        ..allowMotion = true
        ..allowCamera = true;
    });
    tearDown(() => server.stop());
    Future<ToolResult> call(String tool, Map<String, dynamic> args) => server.llm.tools.call(tool, args, caller: 'test');
    Future<List<String>> names() async => [for (final t in await server.llm.tools.list()) t.name];
    Future<Map> status() async => jsonDecode((await call('get_status', {})).text) as Map;

    test('a car-like base: no turning on the spot', () async {
      final e = await mcu(server);
      e.send(pub('/mobile_robot_info', {'enabled': true, 'min_turning_radius': 0.4}));
      await e.drain();
      expect(await names(), containsAll(['move']));
      expect(await names(), isNot(contains('turn')));
      expect((await call('turn', {'angle_deg': 30})).reason, contains(ToolReason.invalidArgs));
      expect((await status())['turns_on_spot'], false);
    });

    test('spin_joint: offered for a joint moved by its speed; it sends /joint_command and stops it', () async {
      final e = await join(server, ['/joint_command', '/joint_trajectory']);
      e.send(pub('/joint_info', {
        'enabled': true,
        'joints': [
          {'name': 'table', 'type': 'continuous', 'command': 'velocity', 'max_speed': 2.0},
          {'name': 'neck', 'min': -1.0, 'max': 1.0},
        ]
      }));
      await e.drain();
      expect(await names(), containsAll(['spin_joint', 'move_servo']));
      final list = await server.llm.tools.list();
      final servo = list.firstWhere((t) => t.name == 'move_servo');
      expect(((servo.inputSchema['properties'] as Map)['joint'] as Map)['enum'], ['neck']);
      final r = await call('spin_joint', {'joint': 'table', 'speed_percent': 50, 'seconds': 0.2});
      expect(r.ok, true, reason: r.text);
      final cmds = sent('/joint_command', await e.drain());
      expect(cmds.first['name'], ['table']);
      expect(cmds.first['velocity'], [1.0]);
      expect(cmds.last['velocity'], [0.0]);
      expect((await call('spin_joint', {'joint': 'neck', 'speed_percent': 50, 'seconds': 0.1})).ok, false);
    });

    test('cameras: put together from the devices; look takes the one named; get_status tells where they are', () async {
      final w = await join(server, ['/cameras']);
      final phone = await app(server);
      phone.send(pub('/cameras', {
        'cameras': [{'name': 'phone', 'parent': 'base_link', 'hfov': 1.0}]
      }));
      final arm = await join(server, ['/camera/snapshot']);
      arm.send({'op': 'advertise', 'topic': '/camera/snapshot/result'});
      arm.send(pub('/cameras', {
        'cameras': [{'name': 'hand', 'parent': 'arm', 'depth': 'rgbd'}, {'name': 'phone'}]
      }));
      final got = sent('/cameras', await w.drain()).last['cameras'] as List;
      expect([for (final c in got) c['name']], ['phone', 'hand']); // the first phone counts
      final look = (await server.llm.tools.list()).firstWhere((t) => t.name == 'look');
      expect(((look.inputSchema['properties'] as Map)['camera'] as Map)['enum'], ['phone', 'hand']);
      phone.inbox.clear();
      arm.inbox.clear();
      final asked = call('look', {'camera': 'hand'});
      await Future<void>.delayed(const Duration(milliseconds: 80));
      final req = sent('/camera/snapshot', arm.inbox).single;
      expect(req['camera'], 'hand');
      arm.send(pub('/camera/snapshot/result', {'id': req['id'], 'status': 'succeeded', 'mime': 'image/jpeg', 'data': 'AAAA'}));
      expect((await asked).image?.data, 'AAAA');
      final cams = (await status())['cameras'] as List;
      expect(cams.last, {'name': 'hand', 'on': 'arm', 'measures_depth': true});
    });

    test('look with no camera named: the phone\'s, or the only other one when there is no phone', () async {
      final arm = await join(server, ['/camera/snapshot']);
      arm.send({'op': 'advertise', 'topic': '/camera/snapshot/result'});
      arm.send(pub('/cameras', {
        'cameras': [{'name': 'hand', 'parent': 'arm'}]
      }));
      await arm.drain();
      final asked = call('look', {});
      await Future<void>.delayed(const Duration(milliseconds: 80));
      final req = sent('/camera/snapshot', arm.inbox).single;
      expect(req['camera'], 'hand');
      arm.send(pub('/camera/snapshot/result', {'id': req['id'], 'status': 'succeeded', 'mime': 'image/jpeg', 'data': 'AAAA'}));
      expect((await asked).ok, true);
    });

    test('values of any sensor: several messages of one sender add up, by name; batteries by place; problems', () async {
      final w = await join(server, ['/sensor_values', '/battery_state', '/diagnostics']);
      final x = await ext(server);
      x.send(pub('/sensor_values', {'device': 'garden', 'values': [{'name': 'soil/moisture', 'value': 0.31, 'unit': '%'}]}));
      x.send(pub('/sensor_values', {'device': 'garden', 'values': [{'name': 'air/temperature', 'value': 21.5, 'unit': 'C'}]}));
      x.send(pub('/sensor_values', {'device': 'garden', 'values': [{'name': 'soil/moisture', 'value': 0.29, 'unit': '%'}]}));
      x.send(pub('/battery_state', {'location': 'base', 'voltage': 7.4, 'percentage': 0.5}));
      final phone = await app(server);
      phone.send(pub('/battery_state', {'location': 'phone', 'percentage': 0.81, 'power_supply_status': 1}));
      x.send(pub('/diagnostics', {
        'status': [
          {'level': 2, 'name': 'garden: pump', 'message': 'no current'},
          {'level': 1, 'name': 'garden: tank', 'message': 'low'},
        ]
      }));
      x.send(pub('/diagnostics', {'status': [{'level': 0, 'name': 'garden: tank'}]}));
      final handed = await w.drain();
      expect(sent('/sensor_values', handed), hasLength(3)); // handed on as they are
      expect(sent('/battery_state', handed), hasLength(2));
      final s = await status();
      expect(s['sensor_values'], {
        'garden': {
          'soil/moisture': {'value': 0.29, 'unit': '%'},
          'air/temperature': {'value': 21.5, 'unit': 'C'},
        }
      });
      expect(s['batteries'], {
        'base': {'percent': 50, 'voltage_v': 7.4},
        'phone': {'percent': 81, 'charging': true},
      });
      expect(s['problems'], [{'part': 'garden: pump', 'level': 'error', 'message': 'no current'}]);
      await x.close();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      final after = await status();
      expect(after['sensor_values'], null);
      expect(after['batteries'], {'phone': {'percent': 81, 'charging': true}});
    });

    test('the emergency stop: nothing that moves is handed on, the LLM may not move, all are told, until released', () async {
      final e = await join(server, ['/cmd_vel', '/joint_trajectory', '/joint_command', '/emergency_stop']);
      e.send(pub('/mobile_robot_info', {'enabled': true}));
      final w = await join(server, ['/emergency_stop']);
      final x = await ext(server);
      expect(sent('/emergency_stop', await w.drain()).single['data'], false); // told what it is on joining
      w.send(pub('/emergency_stop', {'data': true}));
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(sent('/emergency_stop', await w.drain()).single['data'], true);
      final atDevice = await e.drain();
      expect(sent('/emergency_stop', atDevice).last['data'], true);
      expect(sent('/cmd_vel', atDevice), isNotEmpty); // a stop went out
      x.send(pub('/cmd_vel', twist));
      x.send(pub('/joint_command', {'name': ['a'], 'velocity': [1.0]}));
      expect(sent('/cmd_vel', await e.drain()), isEmpty);
      expect((await call('move', {'distance_m': 0.1})).reason, ToolReason.emergencyStop);
      expect((await status())['emergency_stop'], true);
      final later = await join(server, ['/emergency_stop']);
      expect(sent('/emergency_stop', await later.drain()).single['data'], true);
      w.send(pub('/emergency_stop', {'data': false}));
      await Future<void>.delayed(const Duration(milliseconds: 50));
      x.send(pub('/cmd_vel', twist));
      expect(sent('/cmd_vel', await e.drain()), hasLength(1));
    });
  });
}
