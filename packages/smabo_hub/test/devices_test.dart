// Several devices (the esp32 role), and a program outside that is one of them.
import 'dart:convert';

import 'package:smabo_hub/smabo_hub.dart';
import 'package:test/test.dart';

import 'helpers.dart';

/// The settings go as JSON in a string, the rest as it is.
Map<String, dynamic> said(String topic, Map<String, dynamic> data) =>
    pub(topic, topic.endsWith('/config') ? {'data': jsonEncode(data)} : data);
Map<String, dynamic> joint(String name) =>
    {'name': name, 'type': 'revolute', 'min': -1.5, 'max': 1.5, 'enabled': true, 'reads_position': true};
Map<String, dynamic> config({bool drive = true, bool servos = true}) => {
      'modes': {'encoder_drive': drive, 'servos': servos},
      'dc': {'max_linear': 0.3, 'wheel_separation': 0.13},
      'servos': {'joints': {'neck': {'min_angle': -45, 'max_angle': 45, 'enabled': true}}},
    };
Map<String, dynamic> cmd(double v) => {'linear': {'x': v, 'y': 0, 'z': 0}, 'angular': {'x': 0, 'y': 0, 'z': 0}};
Map<String, dynamic> servo(List<String> names) => {
      'joint_names': names,
      'points': [{'positions': [for (final _ in names) 0.1], 'time_from_start': {'sec': 0, 'nanosec': 0}}]
    };
List<String> jointNames(List<Map<String, dynamic>> got) => [
      for (final j in (got.lastWhere((f) => f['topic'] == '/joint_info')['msg'] as Map)['joints'] as List)
        (j as Map)['name'] as String
    ];

void main() {
  late Hub hub;
  setUp(() async => hub = await startHub());
  tearDown(() => hub.stop());

  test('an ESP32 with the wheels and a program with the arm: one robot', () async {
    final w = await web(hub), e = await esp32(hub), arm = await esp32(hub);
    e.send(said('/config', config()));
    arm.send(said('/joint_info', {'enabled': true, 'joints': [joint('elbow')]}));
    final got = await w.drain();
    expect(jointNames(got), unorderedEquals(['neck', 'elbow']));
    expect(topics(got), contains('/mobile_robot_info'));
    await e.drain();
    await arm.drain();

    w.send(pub('/joint_trajectory', servo(['elbow'])));
    expect(topics(await arm.drain()), contains('/joint_trajectory'));
    expect(topics(await e.drain()), isNot(contains('/joint_trajectory')));
    w.send(pub('/joint_trajectory', servo(['neck'])));
    expect(topics(await e.drain()), contains('/joint_trajectory'));
    expect(topics(await arm.drain()), isNot(contains('/joint_trajectory')));

    await w.drain();
    await arm.close();
    final left = await w.drain();
    expect(jointNames(left), ['neck']);
    expect(left.where((f) => f['op'] == 'notice' && f['event'] == 'disconnected'), isEmpty);
    await e.close();
    expect((await w.drain()).where((f) => f['op'] == 'notice' && f['event'] == 'disconnected'), hasLength(1));
  });

  test('a device whose servos are off does not add its joints to another\'s', () async {
    final w = await web(hub), e = await esp32(hub), arm = await esp32(hub);
    e.send(said('/config', config(servos: false)));
    arm.send(said('/joint_info', {'enabled': true, 'joints': [joint('elbow')]}));
    expect(jointNames(await w.drain()), ['elbow']);
  });

  test('/cmd_vel goes only to the device that says it is the base', () async {
    final w = await web(hub), e = await esp32(hub), base = await esp32(hub);
    e.send(said('/config', config()));
    base.send(said('/mobile_robot_info', {'enabled': true, 'measured': true}));
    await w.drain();
    await e.drain();
    await base.drain();
    w.send(pub('/cmd_vel', cmd(0.1)));
    expect(topics(await base.drain()), contains('/cmd_vel'));
    expect(topics(await e.drain()), isNot(contains('/cmd_vel')));
    // the wheels of the other device do not make the robot's position
    e.send(pub('/wheel_vels', {'left': 0.1, 'right': 0.1, 'dt': 0.1}));
    expect(topics(await w.drain()), isNot(contains('/odom')));
    await base.close();
    await Future<void>.delayed(const Duration(milliseconds: 100));
    w.send(pub('/cmd_vel', cmd(0.1)));
    expect(topics(await e.drain()), contains('/cmd_vel'));
  });

  test('a program that is a device and an extension does not hear itself; others do', () async {
    final me = await ext(hub), other = await ext(hub), dev = await esp32(hub);
    me.send(said('/hello', {'protocol': HubTables.version, 'client': 'mine', 'version': '1', 'program': 'mine-1'}));
    dev.send(said('/hello', {'protocol': HubTables.version, 'client': 'mine', 'version': '1', 'program': 'mine-1'}));
    await me.drain();
    await other.drain();
    dev.send(pub('/joint_states', {'name': ['elbow'], 'position': [0.2]}));
    expect(topics(await other.drain()), contains('/joint_states'));
    expect(topics(await me.drain()), isNot(contains('/joint_states')));
  });

  test('a person driving comes before another program, which goes on a second later', () async {
    final w = await web(hub), x = await ext(hub), e = await esp32(hub);
    await e.drain();
    x.send(pub('/cmd_vel', cmd(0.2)));
    expect(topics(await e.drain()), contains('/cmd_vel'));
    w.send(pub('/cmd_vel', cmd(0.1)));
    await e.drain();
    x.send(pub('/cmd_vel', cmd(0.2)));
    expect(topics(await e.drain()), isNot(contains('/cmd_vel')));
    x.send(pub('/cmd_vel', cmd(0))); // a stop always goes through
    expect(topics(await e.drain()), contains('/cmd_vel'));
    await Future<void>.delayed(Hub.handFirst);
    x.send(pub('/cmd_vel', cmd(0.2)));
    expect(topics(await e.drain()), contains('/cmd_vel'));
  });

  test('a person moving the arm comes before another program the same way', () async {
    final w = await web(hub), x = await ext(hub), e = await esp32(hub);
    final arm = {'joint_names': ['elbow'], 'points': []};
    await e.drain();
    w.send(pub('/joint_trajectory', arm));
    await e.drain();
    x.send(pub('/joint_trajectory', arm));
    x.send(pub('/cmd_vel', cmd(0.2))); // the person did not drive: this goes on
    expect(topics(await e.drain()), ['/cmd_vel']);
    await Future<void>.delayed(Hub.handFirst);
    x.send(pub('/joint_trajectory', arm));
    expect(topics(await e.drain()), contains('/joint_trajectory'));
  });

  test('the LLM\'s drive ends when the base leaves, also with another device there', () async {
    hub.llm.tools.permissions.allowMotion = true;
    final e = await esp32(hub), base = await esp32(hub);
    e.send(said('/config', config(drive: false)));
    base.send(said('/mobile_robot_info', {'enabled': true, 'measured': false}));
    await base.drain();
    final going = hub.llm.tools.call('move', {'distance_m': 1.0}, caller: 'test');
    await Future<void>.delayed(const Duration(milliseconds: 200));
    await base.close();
    expect((await going).reason, ToolReason.esp32NotConnected);
  });
}
