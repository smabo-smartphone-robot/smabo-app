// Any program, any topic, to whoever asked for it.
import 'package:smabo_hub/smabo_hub.dart';
import 'package:test/test.dart';

import 'helpers.dart';

void main() {
  late Hub hub;
  setUp(() async => hub = await startHub());
  tearDown(() => hub.stop());

  test('a command goes to every device and program that asked', () async {
    final a = await esp32(hub), b = await esp32(hub), x = await join(hub, []), y = await join(hub, ['/cmd_vel']);
    await a.drain();
    await b.drain(0);
    x.send(pub('/cmd_vel', twist));
    expect(topics(await a.drain()), ['/cmd_vel']);
    expect(topics(await b.drain(0)), ['/cmd_vel']);
    expect(topics(await y.drain(0)), ['/cmd_vel']);
    expect(topics(await x.drain(0)), isEmpty);
  });

  test('topics of its own go to whoever asks', () async {
    final x = await join(hub, []), y = await join(hub, ['/my/data', '/temperature']);
    final w = await web(hub), a = await app(hub), e = await esp32(hub);
    await w.drain();
    await a.drain(0);
    x.send(pub('/my/data', {'data': 1}));
    e.send(pub('/temperature', {'temperature': 21})); // a sensor the user added to the ESP32
    expect(topics(await y.drain()), ['/my/data', '/temperature']);
    expect(topics(await w.drain(0)), isNot(contains('/my/data')));
    expect(topics(await a.drain(0)), isEmpty);
  });

  test('what only the hub says cannot be sent, and photos cannot be read', () async {
    final x = await join(hub, ['/camera/snapshot/result']);
    final w = await web(hub), a = await app(hub);
    await w.drain();
    await a.drain(0);
    for (final t in HubTables.serverOnly) {
      x.send(pub(t, {}));
    }
    await x.drain();
    expect(topics(await a.drain(0)), isEmpty);
    hub.llm.tools.permissions.allowCamera = true;
    final photo = hub.llm.tools.call('look', {}, caller: 'test');
    final asked = (await a.drain()).singleWhere((f) => f['topic'] == '/camera/snapshot');
    a.send(pub('/camera/snapshot/result', {'id': asked['msg']['id'], 'status': 'succeeded', 'mime': 'image/jpeg', 'data': 'QUJD'}));
    expect((await photo).image?.data, 'QUJD');
    expect(topics(await w.drain()), isEmpty);
    expect(topics(await x.drain(0)), isEmpty);
  });

  test('a program that only listens to a command does not count as doing it', () async {
    await join(hub, ['/speech/say']);
    expect((await hub.llm.tools.call('say', {'text': 'hi'}, caller: 'test')).reason, ToolReason.nobodyThere);
  });

  test('robot data from one that did not say it is a device is handed on, but the hub does not use it', () async {
    final x = await join(hub, []), w = await web(hub);
    await w.drain();
    x.send(pub('/wheel_vels', {'left': 0.2, 'right': 0.2, 'dt': 0.1}));
    x.send(pub('/config', {'data': '{"dc": {"wheel_separation": 0.9}}'}));
    final got = topics(await w.drain());
    expect(got, containsAll(['/wheel_vels', '/config']));
    expect(got.toSet().intersection({'/odom', '/joint_info', '/mobile_robot_info'}), isEmpty);
    expect(hub.robot.odom.x, 0);
  });

  test('/server/clients tells which topics each uses', () async {
    final w = await web(hub), x = await join(hub, ['/odom']);
    x
      ..send(hello('mine'))
      ..send(pub('/cmd_vel', twist));
    final e = clients(await w.drain(300)).singleWhere((c) => c['name'] == 'mine');
    expect([e['publishes'], e['reads']], [['/cmd_vel', '/hello'], ['/odom']]);
  });
}
