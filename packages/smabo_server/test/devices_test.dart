// Several devices, and a program that is one of them besides what else it does.
import 'package:smabo_server/smabo_server.dart';
import 'package:test/test.dart';

import 'mcu_info.dart';
import 'helpers.dart';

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
  late Server server;
  setUp(() async => server = await startServer());
  tearDown(() => server.stop());

  test('a microcontroller with the wheels and a program with the arm: one robot', () async {
    final w = await web(server), e = await mcu(server), arm = await mcu(server);
    describe(e, config());
    arm.send(pub('/joint_info', {'enabled': true, 'joints': [joint('elbow')]}));
    final got = await w.drain();
    expect(jointNames(got), unorderedEquals(['neck', 'elbow']));
    expect(topics(got), contains('/mobile_robot_info'));
    await e.drain();
    await arm.drain();

    // as it is, every device gets a command
    w.send(pub('/joint_trajectory', servo(['elbow'])));
    expect(topics(await arm.drain()), contains('/joint_trajectory'));
    expect(topics(await e.drain()), contains('/joint_trajectory'));

    await w.drain();
    await arm.close();
    final left = await w.drain();
    expect(jointNames(left), ['neck']);
    expect(clients(left).where((c) => c['robot'] == true), hasLength(1));
    await e.close();
    expect(clients(await w.drain()).where((c) => c['robot'] == true), isEmpty);
  });

  test('a device whose servos are off does not add its joints to another\'s', () async {
    final w = await web(server), e = await mcu(server), arm = await mcu(server);
    describe(e, config(servos: false));
    arm.send(pub('/joint_info', {'enabled': true, 'joints': [joint('elbow')]}));
    expect(jointNames(await w.drain()), ['elbow']);
  });

  test('no /odom is made of the wheels, of the base or of another device', () async {
    final w = await web(server), e = await mcu(server), base = await mcu(server);
    describe(e, config());
    e.send(pub('/mobile_robot_info', {'enabled': false}));
    base.send(pub('/mobile_robot_info', {'enabled': true, 'measured': true}));
    await w.drain();
    e.send(pub('/joint_states', wheelsAt(0.1, 0.1)));
    base.send(pub('/joint_states', wheelsAt(0.1, 0.1)));
    expect(topics(await w.drain()), isNot(contains('/odom')));
  });

  test('one connection is a device and all else it wants to be; it does not hear itself', () async {
    final me = await ext(server), other = await ext(server), w = await web(server);
    me.send(pub('/joint_info', {'joints': [joint('elbow')]}));
    me.send(pub('/tools/list', {'tools': []}));
    await me.drain();
    await other.drain(0);
    me.send(pub('/joint_states', {'name': ['elbow'], 'position': [0.2]}));
    expect(topics(await other.drain()), contains('/joint_states'));
    expect(topics(await me.drain(0)), isNot(contains('/joint_states')));
    expect(server.llm.tools.motion.servoAngles['elbow'], closeTo(11.46, 0.01));
    w.send(pub('/joint_trajectory', servo(['elbow'])));
    expect(topics(await me.drain()), ['/joint_trajectory']);
  });

  test('no one comes first: a browser and another program both reach the robot', () async {
    final w = await web(server), x = await ext(server), e = await mcu(server);
    await e.drain();
    w.send(pub('/cmd_vel', cmd(0.1)));
    await e.drain();
    x.send(pub('/cmd_vel', cmd(0.2)));
    x.send(pub('/joint_trajectory', servo(['elbow'])));
    expect(topics(await e.drain()), ['/cmd_vel', '/joint_trajectory']);
  });

  test('the LLM\'s drive ends when the base leaves, also with another device there', () async {
    server.llm.tools.permissions.allowMotion = true;
    final e = await mcu(server), base = await mcu(server);
    describe(e, config(drive: false));
    base.send(pub('/mobile_robot_info', {'enabled': true, 'measured': false}));
    await base.drain();
    final going = server.llm.tools.call('move', {'distance_m': 1.0}, caller: 'test');
    await Future<void>.delayed(const Duration(milliseconds: 200));
    await base.close();
    expect((await going).reason, ToolReason.noRobot);
  });
}
