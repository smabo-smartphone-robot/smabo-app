// Routing, and the extension.
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:smabo_server/smabo_server.dart';
import 'package:test/test.dart';

import 'helpers.dart';

void main() {
  late dynamic server;
  setUp(() async => server = await startServer());
  tearDown(() async => server.stop());

  test('a drive command reaches smabo-mcu', () async {
    final e = await mcu(server);
    final w = await web(server);
    await w.drain(50);
    w.send(pub('/cmd_vel', twist));
    final got = await e.drain();
    expect(got, anyElement(equals({'op': 'publish', 'topic': '/cmd_vel', 'msg': twist})));
    expect(got.every((f) => f['op'] == 'publish'), isTrue); // housekeeping is not relayed
  });

  test('reports clients joining and leaving', () async {
    var calls = 0;
    (server as Server).onClientsChanged = () => calls++;
    final e = await mcu(server);
    final w = await web(server);
    await w.drain();
    expect((server.clients.length, calls > 0), (2, true));
    calls = 0;
    await e.close();
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect((server.clients.length, calls), (1, 1));
  });

  test('a command goes to who asked for it, not to the others', () async {
    final e = await mcu(server);
    final a = await app(server);
    final w = await web(server);
    await w.drain(50);
    w.send(pub('/robot_face/expression', {'data': 'Angry'}));
    expect(await a.drain(), anyElement(equals(pub('/robot_face/expression', {'data': 'Angry'}))));
    expect(topics(await e.drain()), isNot(contains('/robot_face/expression')));
  });

  test('what the base says sets the odometry; /wheel_vels becomes /odom', () async {
    final e = await mcu(server);
    final w = await web(server);
    await w.drain(50);
    e.send(pub('/mobile_robot_info', {'enabled': true, 'wheel_separation': 0.5}));
    // turning in place: wz = (right - left) / separation = 0.2 / 0.5
    e.send(pub('/wheel_vels', {'left': -0.1, 'right': 0.1, 'dt': 0.1}));
    final got = await w.drain();
    expect(topics(got), containsAll(['/mobile_robot_info', '/odom', '/wheel_vels']));
    final odom = got.lastWhere((f) => f['topic'] == '/odom');
    expect(((odom['msg'] as Map)['twist']['twist']['angular']['z'] as num), closeTo(0.4, 1e-6));
    expect(got.lastWhere((f) => f['topic'] == '/wheel_vels')['msg'], {'left': -0.1, 'right': 0.1, 'dt': 0.1});
  });

  test('with the odometry off, /wheel_vels passes on and no /odom is made', () async {
    final e = await mcu(server);
    final w = await web(server);
    final x = await ext(server);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    await w.drain(0);
    e.send(pub('/mobile_robot_info', {'enabled': true}));
    await x.drain(50);
    server.odomEnabled = false;
    e.send(pub('/wheel_vels', {'left': 0.1, 'right': 0.1, 'dt': 0.1}));
    for (final got in [topics(await w.drain()), topics(await x.drain())]) {
      expect(got, contains('/wheel_vels'));
      expect(got, isNot(contains('/odom')));
    }
    server.odomEnabled = true;
    e.send(pub('/wheel_vels', {'left': 0.1, 'right': 0.1, 'dt': 0.1}));
    expect(topics(await w.drain()), contains('/odom'));
  });

  test('any path connects, and changes nothing', () async {
    for (final path in ['', 'x', 'a/b']) {
      final ws = await WebSocket.connect('ws://127.0.0.1:${server.port}/$path');
      await ws.close();
    }
  });

  test('/server/info on joining; /hello gives a name, is not relayed and changes nothing else', () async {
    final w = await web(server);
    final e = await TestWs.connect(server.port); // asks for nothing
    final first = await e.next();
    expect(first['topic'], '/server/info');
    expect(first['msg'], {'protocol': ServerTables.version, 'server': 'smabo-server', 'version': server.version, 'in_app': false});
    Map of(List<Map<String, dynamic>> frames) => clients(frames).last;
    var me = of(await w.drain());
    expect((me['name'], me['addr'], me['protocol'], me['robot']), ('127.0.0.1', '127.0.0.1', 0, false));
    expect(me['since'], isA<int>());
    e.send(pub('/hello', {'protocol': 0, 'client': 'smabo-mcu', 'version': '0.1.0', 'http_port': 80}));
    final got = await w.drain();
    expect(topics(got), isEmpty);
    me = of(got);
    expect((me['name'], me['version'], me['protocol'], me['http_port']), ('smabo-mcu', '0.1.0', 0, 80));
    await e.close();
    expect(clients(await w.drain()), hasLength(1));
  });

  group('camera preview (the phone is the camera peer)', () {
    test('web signalling goes to the app, the app offer goes to web', () async {
      final a = await app(server);
      final w = await web(server);
      await a.drain(50);
      w.send(pub('/webrtc/preview', {'enabled': true, 'peer': 'p1'}));
      expect(topics(await a.drain()), contains('/webrtc/preview'));
      a.send(pub('/webrtc/preview/offer', {'peer': 'p1', 'sdp': 'x'}));
      expect(topics(await w.drain()), contains('/webrtc/preview/offer'));
    });

    test('a closed browser stops its preview at the app', () async {
      final a = await app(server);
      final w = await web(server);
      w.send(pub('/webrtc/preview', {'enabled': true, 'peer': 'p9'}));
      await a.drain();
      await w.close();
      final off = (await a.drain()).where((f) => f['topic'] == '/webrtc/preview').toList();
      expect(off.single['msg'], {'enabled': false, 'peer': 'p9'});
    });
  });

  group('image processing in the app', () {
    test('settings go to the app; results, tracking and joints flow', () async {
      final e = await mcu(server);
      final a = await app(server);
      final w = await web(server);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      await a.drain(0);
      await e.drain(0);
      w.send(pub('/vision/config/set', {'data': '{"mode": "face"}'}));
      e.send(pub('/joint_info', {'joints': [{'name': 'head_pan', 'min': -1, 'max': 1}]}));
      e.send(pub('/joint_states', {'name': ['head_pan'], 'position': [0.1]}));
      expect(topics(await a.drain()), containsAll(['/vision/config/set', '/joint_info', '/joint_states']));
      expect(topics(await e.drain()), isNot(contains('/vision/config/set')));

      await w.drain(0);
      a.send(pub('/vision/config', {'data': '{"mode": "face"}'}));
      a.send(pub('/vision/detections', {'detections': []}));
      a.send(pub('/vision/markers', {'data': '7'}));
      a.send(pub('/joint_trajectory', {'joint_names': ['head_pan']}));
      a.send(pub('/cmd_vel', twist));
      expect(topics(await e.drain()), ['/joint_trajectory', '/cmd_vel']);
      expect(topics(await w.drain()), ['/vision/config', '/vision/detections', '/vision/markers']);
    });

    test('a browser that joins later gets the app\'s vision config', () async {
      final a = await app(server);
      a.send(pub('/vision/config', {'data': '{"mode": "face"}'}));
      await Future<void>.delayed(const Duration(milliseconds: 50));
      final w = await web(server);
      expect(topics(await w.drain()), contains('/vision/config'));
      await a.close();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      final w2 = await web(server);
      expect(topics(await w2.drain()), isNot(contains('/vision/config')));
    });
  });

  group('extension (a program outside the phone, e.g. smabo-ros)', () {
    test('ext gets the sensors; its commands reach the robot', () async {
      final e = await mcu(server);
      final a = await app(server);
      final w = await web(server);
      final x = await ext(server);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      e.send(pub('/mobile_robot_info', {'enabled': true}));
      await w.drain();
      await x.drain(0);
      e.send(pub('/scan', {'ranges': [1.0]}));
      e.send(pub('/wheel_vels', {'left': 0.1, 'right': 0.1, 'dt': 0.1}));
      a.send(pub('/imu/data', {'x': 1}));
      w.send(pub('/vision/config/set', {'data': '{}'}));
      final got = topics(await x.drain());
      expect(got, containsAll(['/scan', '/wheel_vels', '/odom', '/imu/data']));
      expect(got, isNot(contains('/vision/config/set')));

      await e.drain(0);
      await a.drain(0);
      x.send(pub('/cmd_vel', twist));
      x.send(pub('/robot_face/look_at', {'pose': {}}));
      x.send(pub('/map', {'info': {}})); // nobody asked for it
      expect(topics(await e.drain()), ['/cmd_vel']);
      expect(topics(await a.drain()), ['/robot_face/look_at']);
      expect(topics(await w.drain()), isNot(contains('/map')));
    });

    test('commands reach the app; results reach web and ext', () async {
      final a = await app(server);
      final w = await web(server);
      final x = await ext(server);
      final e = await mcu(server);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      for (final c in [a, w, x, e]) {
        await c.drain(0);
      }
      x.send(pub('/speech/say', {'id': 'r1', 'text': 'hi'}));
      w.send(pub('/robot_face/expression', {'id': 'w1', 'name': 'happy'}));
      expect(topics(await a.drain()), ['/speech/say', '/robot_face/expression']);
      expect(topics(await e.drain()), isEmpty);

      a.send(pub('/speech/say/result', {'id': 'r1', 'status': 'succeeded'}));
      a.send(pub('/robot_face/expression/result', {'id': 'w1', 'status': 'succeeded'}));
      a.send(pub('/phone/config', {'data': '{}'}));
      a.send(pub('/vision/config', {'data': '{}'}));
      expect(topics(await w.drain()),
          containsAll(['/speech/say/result', '/robot_face/expression/result', '/phone/config', '/vision/config']));
      expect(topics(await x.drain()),
          containsAll(['/speech/say/result', '/robot_face/expression/result', '/phone/config', '/vision/config']));
    });

    test("ext reads the commands others send, under the same names, not its own", () async {
      final a = await app(server);
      final w = await web(server);
      final e = await mcu(server);
      final x = await ext(server);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      await x.drain(0);
      w.send(pub('/cmd_vel', twist));
      w.send(pub('/speech/say', {'data': 'hi'}));
      w.send(pub('/ping', {'data': '1'})); // not a command
      a.send(pub('/joint_trajectory', {'joint_names': [], 'points': []}));
      final got = await x.drain();
      expect(topics(got), ['/cmd_vel', '/speech/say', '/joint_trajectory']);
      expect(got.first['msg'], twist);
      // what ext sends itself does not come back to it
      x.send(pub('/cmd_vel', twist));
      x.send(pub('/speech/say', {'data': 'yo'}));
      expect(await x.drain(), isEmpty);
      // the robot still gets them as before
      expect(topics(await e.drain()), containsAll(['/cmd_vel', '/joint_trajectory']));
      expect(topics(await a.drain()), contains('/speech/say'));
    });

    test("a browser without control is not copied to ext", () async {
      final w1 = await web(server);
      final w2 = await web(server);
      final x = await ext(server);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      w1.send(pub('/cmd_vel', twist)); // w1 takes control
      await x.drain();
      w2.send(pub('/cmd_vel', twist));
      expect(topics(await x.drain()), isEmpty);
    });

    test('ext gets the text and vision results unless they are withheld', () async {
      final a = await app(server);
      final x = await ext(server);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      await x.drain(0);
      a.send(pub('/speech_to_text', {'text': 'hello'}));
      a.send(pub('/vision/detections', {'detections': []}));
      expect(topics(await x.drain()), containsAll(['/speech_to_text', '/vision/detections']));

      server.withheld = {'/speech_to_text'};
      a.send(pub('/speech_to_text', {'text': 'hello'}));
      a.send(pub('/vision/markers', {'markers': []}));
      final got = topics(await x.drain());
      expect(got, contains('/vision/markers'));
      expect(got, isNot(contains('/speech_to_text')));
    });

    test('ext gets /odom and /wheel_vels unless they are withheld; web always does', () async {
      final e = await mcu(server);
      final w = await web(server);
      final x = await ext(server);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      await w.drain(0);
      await x.drain(0);
      e.send(pub('/mobile_robot_info', {'enabled': true}));
      await x.drain(50);
      server.withheld = {'/wheel_vels'};
      e.send(pub('/wheel_vels', {'left': 0.1, 'right': 0.1, 'dt': 0.1}));
      var got = topics(await x.drain());
      expect(got, contains('/odom'));
      expect(got, isNot(contains('/wheel_vels')));
      expect(topics(await w.drain()), containsAll(['/odom', '/wheel_vels']));

      server.withheld = {'/odom'};
      e.send(pub('/wheel_vels', {'left': 0.1, 'right': 0.1, 'dt': 0.1}));
      got = topics(await x.drain());
      expect(got, contains('/wheel_vels'));
      expect(got, isNot(contains('/odom')));
    });
  });

  test('serves smabo-web files with an index fallback', () async {
    await server.stop();
    final dir = await Directory.systemTemp.createTemp('web');
    File('${dir.path}/index.html').writeAsStringSync('<html>smabo</html>');
    File('${dir.path}/app.js').writeAsStringSync('x');
    server = await startServer(web: WebFiles.dir(dir.path));
    final client = HttpClient();
    Future<(int, String, String?)> get(String path) async {
      final r = await (await client.get('127.0.0.1', server.port, path)).close();
      return (r.statusCode, await utf8.decodeStream(r), r.headers.contentType?.mimeType);
    }

    expect(await get('/'), (200, '<html>smabo</html>', 'text/html'));
    expect((await get('/app.js')).$3, 'text/javascript');
    expect((await get('/tabs/nav')).$2, '<html>smabo</html>');
    expect((await get('/../../etc/passwd')).$2, '<html>smabo</html>');
    client.close();
  });

  test('serves smabo-web from the release zip', () async {
    await server.stop();
    final zip = ZipEncoder().encode(Archive()
      ..addFile(ArchiveFile.bytes('index.html', utf8.encode('<html>zip</html>')))
      ..addFile(ArchiveFile.bytes('assets/app.js', utf8.encode('x'))));
    server = await startServer(web: WebFiles.zip(zip));
    final client = HttpClient();
    Future<(int, String)> get(String path) async {
      final r = await (await client.get('127.0.0.1', server.port, path)).close();
      return (r.statusCode, await utf8.decodeStream(r));
    }

    expect(await get('/'), (200, '<html>zip</html>'));
    expect(await get('/assets/app.js'), (200, 'x'));
    expect((await get("/nav")).$2, '<html>zip</html>');
    client.close();
  });

  test('a browser reaches a device\'s REST API through its name', () async {
    final device = await HttpServer.bind('127.0.0.1', 0);
    device.listen((r) async {
      final body = await utf8.decodeStream(r);
      r.response.headers.contentType = ContentType.json;
      r.response.write(jsonEncode({'method': r.method, 'path': r.uri.path, 'body': body}));
      await r.response.close();
    });
    final e = await mcu(server);
    final client = HttpClient();
    Future<(int, String)> call(String method, String path, [String body = '']) async {
      final q = await client.openUrl(method, Uri.parse('http://127.0.0.1:${server.port}$path'));
      q.write(body);
      final r = await q.close();
      return (r.statusCode, await utf8.decodeStream(r));
    }

    expect((await call('GET', '/devices/smabo-mcu/config')).$1, 504); // not announced yet
    e.send(hello('smabo-mcu', port: device.port));
    await e.drain(100);
    final (status, text) = await call('POST', '/devices/smabo-mcu/config', '{"a":1}');
    expect(status, 200);
    expect(jsonDecode(text), {'method': 'POST', 'path': '/config', 'body': '{"a":1}'});
    expect((await call('GET', '/devices/robot/x')).$1, 504);
    client.close();
    await device.close(force: true);
  });
}
