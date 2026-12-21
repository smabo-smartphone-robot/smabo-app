// Routing, and the extension.
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:smabo_hub/smabo_hub.dart';
import 'package:test/test.dart';

import 'helpers.dart';

void main() {
  late dynamic hub;
  setUp(() async => hub = await startHub());
  tearDown(() async => hub.stop());

  test('web drive command reaches the ESP32 without its prefix', () async {
    final e = await esp32(hub);
    final w = await web(hub);
    await w.drain(50);
    w.send(pub('/cmd_vel', twist));
    final got = await e.drain();
    expect(got, anyElement(equals({'op': 'publish', 'topic': '/cmd_vel', 'msg': twist})));
    expect(got.every((f) => f['op'] == 'publish'), isTrue); // housekeeping is not relayed
  });

  test('reports clients joining and leaving', () async {
    var calls = 0;
    (hub as Hub).onClientsChanged = () => calls++;
    final e = await esp32(hub);
    final w = await web(hub);
    await w.drain(50);
    expect((hub.count('esp32'), hub.count('web'), calls), (1, 1, 2));
    await e.close();
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect((hub.count('esp32'), calls), (0, 3));
  });

  test('web gets connection notices', () async {
    await esp32(hub);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    final w = await web(hub);
    expect(await w.drain(), anyElement(equals({'op': 'notice', 'source': 'esp32', 'event': 'connected', 'total': 1})));
    final a = await app(hub);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    await a.close();
    final notices = [
      for (final f in await w.drain())
        if (f['op'] == 'notice' && f['source'] == 'app') f['event']
    ];
    expect(notices, ['connected', 'disconnected']);
  });

  test('app topics go to the app, not the ESP32', () async {
    final e = await esp32(hub);
    final a = await app(hub);
    final w = await web(hub);
    await w.drain(50);
    w.send(pub('/robot_face/expression', {'data': 'Angry'}));
    expect(await a.drain(), anyElement(equals(pub('/robot_face/expression', {'data': 'Angry'}))));
    expect(topics(await e.drain()), isNot(contains('/robot_face/expression')));
  });

  test('ESP32 config sets the odometry; /wheel_vels becomes /odom', () async {
    final e = await esp32(hub);
    final w = await web(hub);
    await w.drain(50);
    e.send(pub('/config', {'data': jsonEncode({'dc': {'wheel_separation': 0.5}})}));
    // turning in place: wz = (right - left) / separation = 0.2 / 0.5
    e.send(pub('/wheel_vels', {'left': -0.1, 'right': 0.1, 'dt': 0.1}));
    final got = await w.drain();
    expect(topics(got), containsAll(['/config', '/odom', '/wheel_vels']));
    final odom = got.lastWhere((f) => f['topic'] == '/odom');
    expect(((odom['msg'] as Map)['twist']['twist']['angular']['z'] as num), closeTo(0.4, 1e-6));
    expect(got.lastWhere((f) => f['topic'] == '/wheel_vels')['msg'], {'left': -0.1, 'right': 0.1, 'dt': 0.1});
  });

  test('with the odometry off, /wheel_vels passes on and no /odom is made', () async {
    final e = await esp32(hub);
    final w = await web(hub);
    final x = await ext(hub);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    await w.drain(0);
    await x.drain(0);
    hub.odomEnabled = false;
    e.send(pub('/wheel_vels', {'left': 0.1, 'right': 0.1, 'dt': 0.1}));
    for (final got in [topics(await w.drain()), topics(await x.drain())]) {
      expect(got, contains('/wheel_vels'));
      expect(got, isNot(contains('/odom')));
    }
    hub.odomEnabled = true;
    e.send(pub('/wheel_vels', {'left': 0.1, 'right': 0.1, 'dt': 0.1}));
    expect(topics(await w.drain()), contains('/odom'));
  });

  test('the path is the role; another path cannot connect', () async {
    final e = await esp32(hub);
    for (final path in ['', 'robot', 'web/x']) {
      await expectLater(WebSocket.connect('ws://127.0.0.1:${hub.port}/$path'), throwsA(isA<WebSocketException>()));
    }
    // a web connection stays web whatever it sends: an ESP32's topic does not reach the browsers as data
    final w = await web(hub);
    final x = await ext(hub);
    await w.drain(50);
    await x.drain(50);
    w.send(pub('/wheel_vels', {'left': 0.1, 'right': 0.1, 'dt': 0.1}));
    expect(topics(await x.drain()).where((t) => t == '/wheel_vels' || t == '/odom'), isEmpty);
    expect(hub.count('web'), 1);
    expect(hub.count('esp32'), 1);
    await e.drain(10);
  });

  test('topics not in web\'s table are dropped', () async {
    final e = await esp32(hub);
    final w = await web(hub);
    await w.drain(50);
    w.send(pub('/nav/command', {'data': '{"op": "mapping"}'}));
    w.send(pub('/cmd_vel', twist));
    expect(topics(await e.drain()), ['/server/info', '/cmd_vel']);
  });

  test('/server/info on join, and the hello notice to web', () async {
    final w = await web(hub);
    final e = await esp32(hub);
    final i = info(await e.drain());
    expect(i.first['server'], 'smabo-hub');
    expect(i.first['protocol'], HubTables.version);
    expect(i.first['ext'], false);
    await w.drain(0);
    e.send(pub('/hello', {'protocol': HubTables.version, 'client': 'smabo-esp32', 'version': '0.1.0'}));
    expect(info(await e.drain()), isNotEmpty);
    final notes = [for (final f in await w.drain()) if (f['event'] == 'hello') f];
    expect(notes, [
      {'op': 'notice', 'source': 'esp32', 'event': 'hello', 'client': 'smabo-esp32', 'version': '0.1.0',
       'protocol': HubTables.version, 'expected': HubTables.version, 'ok': true}
    ]);
    final w2 = await web(hub);
    expect([for (final f in await w2.drain()) if (f['event'] == 'hello') f], notes);
  });

  test('protocol mismatch is flagged and /hello is not relayed', () async {
    final e = await esp32(hub);
    final a = await app(hub);
    final w = await web(hub);
    await w.drain(50);
    await e.drain(0);
    a.send(pub('/hello', {'protocol': 0, 'client': 'smabo-app', 'version': '0.0.9'}));
    final notes = [for (final f in await w.drain()) if (f['event'] == 'hello') f];
    expect(notes.first['ok'], false);
    expect(notes.first['expected'], HubTables.version);
    expect(topics(await e.drain()), isNot(contains('/hello')));
  });

  group('camera preview (the phone is the camera peer)', () {
    test('web signalling goes to the app, the app offer goes to web', () async {
      final a = await app(hub);
      final w = await web(hub);
      await a.drain(50);
      w.send(pub('/webrtc/preview', {'enabled': true, 'peer': 'p1'}));
      expect(topics(await a.drain()), contains('/webrtc/preview'));
      a.send(pub('/webrtc/preview/offer', {'peer': 'p1', 'sdp': 'x'}));
      expect(topics(await w.drain()), contains('/webrtc/preview/offer'));
    });

    test('a closed browser stops its preview at the app', () async {
      final a = await app(hub);
      final w = await web(hub);
      w.send(pub('/webrtc/preview', {'enabled': true, 'peer': 'p9'}));
      await a.drain();
      await w.close();
      final off = (await a.drain()).where((f) => f['topic'] == '/webrtc/preview').toList();
      expect(off.single['msg'], {'enabled': false, 'peer': 'p9'});
    });
  });

  group('image processing in the app', () {
    test('settings go to the app; results, tracking and joints flow', () async {
      final e = await esp32(hub);
      final a = await app(hub);
      final w = await web(hub);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      await a.drain(0);
      await e.drain(0);
      w.send(pub('/vision/config', {'data': '{"mode": "face"}'}));
      e.send(pub('/config', {'data': '{"servos": {"joints": {"head_pan": {}}}}'}));
      e.send(pub('/joint_states', {'name': ['head_pan'], 'position': [0.1]}));
      expect(topics(await a.drain()), containsAll(['/vision/config', '/config', '/joint_states']));
      expect(topics(await e.drain()), isNot(contains('/vision/config')));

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
      final a = await app(hub);
      a.send(pub('/vision/config', {'data': '{"mode": "face"}'}));
      await Future<void>.delayed(const Duration(milliseconds: 50));
      final w = await web(hub);
      expect(topics(await w.drain()), contains('/vision/config'));
      await a.close();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      final w2 = await web(hub);
      expect(topics(await w2.drain()), isNot(contains('/vision/config')));
    });
  });

  group('extension (a program outside the phone, e.g. smabo-ros)', () {
    test('ext gets the sensors; its commands reach the robot', () async {
      final e = await esp32(hub);
      final a = await app(hub);
      final w = await web(hub);
      final x = await ext(hub);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(info(await w.drain()).last['ext'], true);
      await x.drain(0);
      e.send(pub('/scan', {'ranges': [1.0]}));
      e.send(pub('/wheel_vels', {'left': 0.1, 'right': 0.1, 'dt': 0.1}));
      a.send(pub('/imu/data', {'x': 1}));
      w.send(pub('/initialpose', {}));
      w.send(pub('/vision/config', {'data': '{}'}));
      final got = topics(await x.drain());
      expect(got, containsAll(['/scan', '/wheel_vels', '/odom', '/imu/data']));
      // the Nav tab talks to the PC's rosbridge itself; nothing comes through the hub
      expect(got, isNot(contains('/initialpose')));
      expect(got, isNot(contains('/vision/config')));

      await e.drain(0);
      await a.drain(0);
      x.send(pub('/cmd_vel', twist));
      x.send(pub('/robot_face/look_at', {'pose': {}}));
      x.send(pub('/map', {'info': {}})); // not in ext's table: dropped
      expect(topics(await e.drain()), ['/cmd_vel']);
      expect(topics(await a.drain()), ['/robot_face/look_at']);
      expect(topics(await w.drain()), isNot(contains('/map')));
    });

    test('commands reach the app; results reach web and ext', () async {
      final a = await app(hub);
      final w = await web(hub);
      final x = await ext(hub);
      final e = await esp32(hub);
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
      final a = await app(hub);
      final w = await web(hub);
      final e = await esp32(hub);
      final x = await ext(hub);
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
      final w1 = await web(hub);
      final w2 = await web(hub);
      final x = await ext(hub);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      w1.send(pub('/cmd_vel', twist)); // w1 takes control
      await x.drain();
      w2.send(pub('/cmd_vel', twist));
      expect(topics(await x.drain()), isEmpty);
    });

    test('smabo-app hears when an outside program comes and goes', () async {
      final a = await app(hub);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      await a.drain(0);
      final x = await ext(hub);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(info(await a.drain()).last['ext'], true);
      await x.close();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(info(await a.drain()).last['ext'], false);
    });

    test('web gets the list of outside programs: address, hello, time', () async {
      final w = await web(hub);
      await w.drain(0);
      final x = await ext(hub);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      var exts = info(await w.drain()).last['exts'] as List;
      expect(exts, hasLength(1));
      expect(exts.first['addr'], '127.0.0.1');
      expect(exts.first['client'], '');
      expect(exts.first['since'], isA<int>());
      x.send(pub('/hello', {'protocol': HubTables.version, 'client': 'smabo-ros-bridge', 'version': '0.4.0'}));
      await Future<void>.delayed(const Duration(milliseconds: 50));
      exts = info(await w.drain()).last['exts'] as List;
      expect(exts.first['client'], 'smabo-ros-bridge');
      expect(exts.first['version'], '0.4.0');
      final x2 = await ext(hub);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(info(await w.drain()).last['exts'], hasLength(2));
      await x2.close();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(info(await w.drain()).last['exts'], hasLength(1));
      await x.close();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(info(await w.drain()).last['exts'], isEmpty);
    });

    test('ext gets the text and vision results unless they are withheld', () async {
      final a = await app(hub);
      final x = await ext(hub);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      await x.drain(0);
      a.send(pub('/speech_to_text', {'text': 'hello'}));
      a.send(pub('/vision/detections', {'detections': []}));
      expect(topics(await x.drain()), containsAll(['/speech_to_text', '/vision/detections']));

      hub.extWithheld = {'/speech_to_text'};
      a.send(pub('/speech_to_text', {'text': 'hello'}));
      a.send(pub('/vision/markers', {'markers': []}));
      final got = topics(await x.drain());
      expect(got, contains('/vision/markers'));
      expect(got, isNot(contains('/speech_to_text')));
    });

    test('ext gets /odom and /wheel_vels unless they are withheld; web always does', () async {
      final e = await esp32(hub);
      final w = await web(hub);
      final x = await ext(hub);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      await w.drain(0);
      await x.drain(0);
      hub.extWithheld = {'/wheel_vels'};
      e.send(pub('/wheel_vels', {'left': 0.1, 'right': 0.1, 'dt': 0.1}));
      var got = topics(await x.drain());
      expect(got, contains('/odom'));
      expect(got, isNot(contains('/wheel_vels')));
      expect(topics(await w.drain()), containsAll(['/odom', '/wheel_vels']));

      hub.extWithheld = {'/odom'};
      e.send(pub('/wheel_vels', {'left': 0.1, 'right': 0.1, 'dt': 0.1}));
      got = topics(await x.drain());
      expect(got, contains('/wheel_vels'));
      expect(got, isNot(contains('/odom')));
    });
  });

  test('serves smabo-web files with an index fallback', () async {
    await hub.stop();
    final dir = await Directory.systemTemp.createTemp('web');
    File('${dir.path}/index.html').writeAsStringSync('<html>smabo</html>');
    File('${dir.path}/app.js').writeAsStringSync('x');
    hub = await startHub(web: WebFiles.dir(dir.path));
    final client = HttpClient();
    Future<(int, String, String?)> get(String path) async {
      final r = await (await client.get('127.0.0.1', hub.port, path)).close();
      return (r.statusCode, await utf8.decodeStream(r), r.headers.contentType?.mimeType);
    }

    expect(await get('/'), (200, '<html>smabo</html>', 'text/html'));
    expect((await get('/app.js')).$3, 'text/javascript');
    expect((await get('/tabs/nav')).$2, '<html>smabo</html>');
    expect((await get('/../../etc/passwd')).$2, '<html>smabo</html>');
    client.close();
  });

  test('serves smabo-web from the release zip', () async {
    await hub.stop();
    final zip = ZipEncoder().encode(Archive()
      ..addFile(ArchiveFile.bytes('index.html', utf8.encode('<html>zip</html>')))
      ..addFile(ArchiveFile.bytes('assets/app.js', utf8.encode('x'))));
    hub = await startHub(web: WebFiles.zip(zip));
    final client = HttpClient();
    Future<(int, String)> get(String path) async {
      final r = await (await client.get('127.0.0.1', hub.port, path)).close();
      return (r.statusCode, await utf8.decodeStream(r));
    }

    expect(await get('/'), (200, '<html>zip</html>'));
    expect(await get('/assets/app.js'), (200, 'x'));
    expect((await get("/nav")).$2, '<html>zip</html>');
    client.close();
  });

  test('a browser reaches the ESP32\'s REST API through /devices/esp32', () async {
    final device = await HttpServer.bind('127.0.0.1', 0);
    device.listen((r) async {
      final body = await utf8.decodeStream(r);
      r.response.headers.contentType = ContentType.json;
      r.response.write(jsonEncode({'method': r.method, 'path': r.uri.path, 'body': body}));
      await r.response.close();
    });
    final e = await esp32(hub);
    final client = HttpClient();
    Future<(int, String)> call(String method, String path, [String body = '']) async {
      final q = await client.openUrl(method, Uri.parse('http://127.0.0.1:${hub.port}$path'));
      q.write(body);
      final r = await q.close();
      return (r.statusCode, await utf8.decodeStream(r));
    }

    expect((await call('GET', '/devices/esp32/config')).$1, 504); // not announced yet
    e.send(pub('/config_url', {'data': 'http://127.0.0.1:${device.port}'}));
    await e.drain(100);
    final (status, text) = await call('POST', '/devices/esp32/config', '{"a":1}');
    expect(status, 200);
    expect(jsonDecode(text), {'method': 'POST', 'path': '/config', 'body': '{"a":1}'});
    expect((await call('GET', '/devices/robot/x')).$1, 404);
    client.close();
    await device.close(force: true);
  });
}
