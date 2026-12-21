// Programs outside the phone: any name, any topic, to whoever asked for it.
import 'dart:convert';
import 'dart:io';

import 'package:smabo_hub/smabo_hub.dart';
import 'package:test/test.dart';

import 'helpers.dart';

Future<TestWs> joined(Hub hub, String name, List<String> reads) async {
  final c = await TestWs.connect(hub.port, name);
  for (final t in reads) {
    c.send({'op': 'subscribe', 'topic': t});
  }
  await c.drain(50);
  return c;
}

void main() {
  late Hub hub;
  setUp(() async => hub = await startHub());
  tearDown(() => hub.stop());

  test('any name connects without being set up; a path that is no name does not', () async {
    final x = await joined(hub, 'ros', ['/pong']), y = await joined(hub, 'my-logger_2', ['/pong']);
    final e = await esp32(hub);
    e.send(pub('/pong', {'data': '1'}));
    expect(topics(await x.drain()), ['/pong']);
    expect(topics(await y.drain(0)), ['/pong']);
    for (final bad in ['', 'a/b', '-x', 'a.b']) {
      await expectLater(TestWs.connect(hub.port, bad), throwsA(isA<WebSocketException>()), reason: bad);
    }
  });

  test('a command goes to every device and program that asked', () async {
    final a = await esp32(hub), b = await esp32(hub), x = await joined(hub, 'ros', []), y = await joined(hub, 'logger', ['/cmd_vel']);
    await a.drain();
    await b.drain(0);
    x.send(pub('/cmd_vel', twist));
    expect(topics(await a.drain()), ['/cmd_vel']);
    expect(topics(await b.drain(0)), ['/cmd_vel']);
    expect(topics(await y.drain(0)), ['/cmd_vel']);
    expect(topics(await x.drain(0)), isEmpty);
  });

  test('topics of its own go to whoever asks, not to web or the app', () async {
    final x = await joined(hub, 'ros', []), y = await joined(hub, 'mine', ['/my/data', '/temperature']);
    final w = await web(hub), a = await app(hub), e = await esp32(hub);
    w.send({'op': 'subscribe', 'topic': '/my/data'}); // web's topics are fixed
    await w.drain();
    await a.drain(0);
    x.send(pub('/my/data', {'data': 1}));
    e.send(pub('/temperature', {'temperature': 21})); // a sensor the user added to the ESP32
    expect(topics(await y.drain()), ['/my/data', '/temperature']);
    expect(topics(await w.drain(0)), isNot(contains('/my/data')));
    expect(topics(await a.drain(0)), isEmpty);
  });

  test('what only the hub says cannot be sent, and photos cannot be read', () async {
    final x = await joined(hub, 'ros', ['/camera/snapshot', '/camera/snapshot/result']);
    final w = await web(hub), a = await app(hub);
    await w.drain();
    await a.drain(0);
    for (final t in [...HubTables.serverOnly, ...HubTables.internal]) {
      x.send(pub(t, {}));
    }
    hub.llm.tools.host.sendToApp(jsonEncode(pub('/camera/snapshot', {'id': '1'})));
    a.send(pub('/camera/snapshot/result', {'id': '1', 'status': 'aborted'}));
    expect(topics(await w.drain()), isEmpty);
    expect(topics(await a.drain(0)), ['/camera/snapshot']);
    expect(topics(await x.drain(0)), isEmpty);
  });

  test('robot data from a program outside is handed on, but the hub does not use it', () async {
    final x = await joined(hub, 'ros', []), w = await web(hub);
    await w.drain();
    x.send(pub('/wheel_vels', {'left': 0.2, 'right': 0.2, 'dt': 0.1}));
    x.send(pub('/config', {'data': '{"dc": {"wheel_separation": 0.9}}'}));
    final got = topics(await w.drain());
    expect(got, containsAll(['/wheel_vels', '/config']));
    expect(got.toSet().intersection({'/odom', '/joint_info', '/mobile_robot_info'}), isEmpty);
    expect(hub.odom.x, 0);
  });

  test('/server/info tells the browsers which topics a program uses', () async {
    final w = await web(hub), x = await joined(hub, 'ros', ['/odom']);
    x.send(pub('/cmd_vel', twist));
    final e = (info(await w.drain(500)).last['exts'] as List).single as Map;
    expect([e['name'], e['publishes'], e['reads']], ['ros', ['/cmd_vel'], ['/odom']]);
  });
}
