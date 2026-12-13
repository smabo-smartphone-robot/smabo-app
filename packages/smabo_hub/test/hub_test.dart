// Routing, ported from the earlier Python server's tests, plus the extension.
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
    w.send(pub('/web/cmd_vel', twist));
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
    w.send(pub('/web/expression', {'data': 'Angry'}));
    expect(await a.drain(), anyElement(equals(pub('/expression', {'data': 'Angry'}))));
    expect(topics(await e.drain()), isNot(contains('/expression')));
  });

  test('ESP32 config sets the odometry; /wheel_vel becomes /odom', () async {
    final e = await esp32(hub);
    final w = await web(hub);
    await w.drain(50);
    e.send(pub('/esp32/config', {'data': jsonEncode({'dc': {'wheel_separation': 0.5}})}));
    // turning in place: wz = (right - left) / separation = 0.2 / 0.5
    e.send(pub('/esp32/wheel_vel', {'left': -0.1, 'right': 0.1, 'dt': 0.1}));
    final got = await w.drain();
    expect(topics(got), containsAll(['/config', '/odom', '/wheel_vel']));
    final odom = got.lastWhere((f) => f['topic'] == '/odom');
    expect(((odom['msg'] as Map)['twist']['twist']['angular']['z'] as num), closeTo(0.4, 1e-6));
    expect(got.lastWhere((f) => f['topic'] == '/wheel_vel')['msg'], {'left': -0.1, 'right': 0.1, 'dt': 0.1});
  });

  test('with the odometry off, /wheel_vel passes on and no /odom is made', () async {
    final e = await esp32(hub);
    final w = await web(hub);
    final x = await ext(hub);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    await w.drain(0);
    await x.drain(0);
    hub.odomEnabled = false;
    e.send(pub('/esp32/wheel_vel', {'left': 0.1, 'right': 0.1, 'dt': 0.1}));
    for (final got in [topics(await w.drain()), topics(await x.drain())]) {
      expect(got, contains('/wheel_vel'));
      expect(got, isNot(contains('/odom')));
    }
    hub.odomEnabled = true;
    e.send(pub('/esp32/wheel_vel', {'left': 0.1, 'right': 0.1, 'dt': 0.1}));
    expect(topics(await w.drain()), contains('/odom'));
  });

  test('frames before the role is known are ignored', () async {
    final e = await esp32(hub);
    final stranger = await TestWs.connect(hub.port);
    stranger.send({'op': 'call_service', 'service': '/rosapi/topics'});
    stranger.send(pub('/cmd_vel', twist));
    expect(topics(await e.drain()).where((t) => t != '/server/info'), isEmpty);
    expect(hub.count('web'), 0);
  });

  test('topics not in web\'s table are dropped', () async {
    final e = await esp32(hub);
    final w = await web(hub);
    await w.drain(50);
    w.send(pub('/web/nav/command', {'data': '{"op": "mapping"}'}));
    w.send(pub('/web/cmd_vel', twist));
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
    e.send(pub('/esp32/hello', {'data': jsonEncode({'protocol': HubTables.version, 'client': 'smabo-esp32', 'version': '0.1.0'})}));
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
    a.send(pub('/app/hello', {'data': jsonEncode({'protocol': 0, 'client': 'smabo-app', 'version': '0.0.9'})}));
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
      w.send(pub('/web/webrtc/preview', {'data': jsonEncode({'on': true, 'peer': 'p1'})}));
      expect(topics(await a.drain()), contains('/webrtc/preview'));
      a.send(pub('/app/webrtc/web_offer', {'data': jsonEncode({'peer': 'p1', 'sdp': 'x'})}));
      expect(topics(await w.drain()), contains('/webrtc/web_offer'));
    });

    test('a closed browser stops its preview at the app', () async {
      final a = await app(hub);
      final w = await web(hub);
      w.send(pub('/web/webrtc/preview', {'data': jsonEncode({'on': true, 'peer': 'p9'})}));
      await a.drain();
      await w.close();
      final off = (await a.drain()).where((f) => f['topic'] == '/webrtc/preview').toList();
      expect(jsonDecode((off.single['msg'] as Map)['data'] as String), {'on': false, 'peer': 'p9'});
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
      w.send(pub('/web/vision/config', {'data': '{"mode": "face"}'}));
      e.send(pub('/esp32/config', {'data': '{"servos": {"joints": {"head_pan": {}}}}'}));
      e.send(pub('/esp32/joint_states', {'name': ['head_pan'], 'position': [0.1]}));
      expect(topics(await a.drain()), containsAll(['/vision/config', '/config', '/joint_states']));
      expect(topics(await e.drain()), isNot(contains('/vision/config')));

      await w.drain(0);
      a.send(pub('/app/vision/config', {'data': '{"mode": "face"}'}));
      a.send(pub('/app/vision/detections', {'detections': []}));
      a.send(pub('/app/vision/markers', {'data': '7'}));
      a.send(pub('/app/servo/command', {'joint_names': ['head_pan']}));
      a.send(pub('/app/cmd_vel', twist));
      expect(topics(await e.drain()), ['/servo/command', '/cmd_vel']);
      expect(topics(await w.drain()), ['/vision/config', '/vision/detections', '/vision/markers']);
    });

    test('a browser that joins later gets the app\'s vision config', () async {
      final a = await app(hub);
      a.send(pub('/app/vision/config', {'data': '{"mode": "face"}'}));
      await Future<void>.delayed(const Duration(milliseconds: 50));
      final w = await web(hub);
      expect(topics(await w.drain()).first, '/vision/config');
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
      e.send(pub('/esp32/scan', {'ranges': [1.0]}));
      e.send(pub('/esp32/wheel_vel', {'left': 0.1, 'right': 0.1, 'dt': 0.1}));
      a.send(pub('/app/imu/data', {'x': 1}));
      w.send(pub('/web/nav/command', {'data': '{"op": "stop"}'}));
      w.send(pub('/web/vision/config', {'data': '{}'}));
      final got = topics(await x.drain());
      expect(got, containsAll(['/scan', '/wheel_vel', '/odom', '/imu/data']));
      // the Nav tab talks to the PC's rosbridge itself; nothing comes through the hub
      expect(got, isNot(contains('/nav/command')));
      expect(got, isNot(contains('/vision/config')));

      await e.drain(0);
      await a.drain(0);
      x.send(pub('/ext/cmd_vel', twist));
      x.send(pub('/ext/look_at', {'pose': {}}));
      x.send(pub('/ext/map', {'info': {}})); // not in the table: still reaches the browsers
      expect(topics(await e.drain()), ['/cmd_vel']);
      expect(topics(await a.drain()), ['/look_at']);
      expect(topics(await w.drain()), contains('/map'));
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
      x.send(pub('/ext/speech/say', {'data': '{"id":"r1","text":"hi"}'}));
      w.send(pub('/web/expression', {'data': '{"id":"w1","name":"happy"}'}));
      expect(topics(await a.drain()), ['/speech/say', '/expression']);
      expect(topics(await e.drain()), isEmpty);

      a.send(pub('/app/speech/say/result', {'data': '{"id":"r1","status":"succeeded"}'}));
      a.send(pub('/app/expression/result', {'data': '{"id":"w1","status":"succeeded"}'}));
      a.send(pub('/app/phone/config', {'data': '{}'}));
      a.send(pub('/app/vision/config', {'data': '{}'}));
      expect(topics(await w.drain()),
          containsAll(['/speech/say/result', '/expression/result', '/phone/config', '/vision/config']));
      expect(topics(await x.drain()),
          containsAll(['/speech/say/result', '/expression/result', '/phone/config', '/vision/config']));
    });

    test("ext sees copies of web's and app's commands under /observed", () async {
      final a = await app(hub);
      final w = await web(hub);
      final e = await esp32(hub);
      final x = await ext(hub);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      await x.drain(0);
      w.send(pub('/web/cmd_vel', twist));
      w.send(pub('/web/speech/say', {'data': 'hi'}));
      w.send(pub('/web/ping', {'data': '1'})); // not a command
      a.send(pub('/app/servo/command', {'joint_names': [], 'points': []}));
      final got = await x.drain();
      expect(topics(got), ['/observed/web/cmd_vel', '/observed/web/speech/say', '/observed/app/servo/command']);
      expect(got.first['msg'], twist);
      // the robot still gets them as before
      expect(topics(await e.drain()), containsAll(['/cmd_vel', '/servo/command']));
      expect(topics(await a.drain()), contains('/speech/say'));
    });

    test("a browser without control is not copied to ext", () async {
      final w1 = await web(hub);
      final w2 = await web(hub);
      final x = await ext(hub);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      w1.send(pub('/web/cmd_vel', twist)); // w1 takes control
      await x.drain();
      w2.send(pub('/web/cmd_vel', twist));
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
      expect(exts.first['client'], isNull);
      expect(exts.first['since'], isA<int>());
      x.send(pub('/ext/hello', {'data': jsonEncode({'protocol': HubTables.version, 'client': 'smabo-ros-bridge', 'version': '0.4.0'})}));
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
      a.send(pub('/app/speech/recognized', {'data': 'hello'}));
      a.send(pub('/app/vision/detections', {'detections': []}));
      expect(topics(await x.drain()), containsAll(['/speech/recognized', '/vision/detections']));

      hub.extWithheld = {'/speech/recognized'};
      a.send(pub('/app/speech/recognized', {'data': 'hello'}));
      a.send(pub('/app/vision/markers', {'markers': []}));
      final got = topics(await x.drain());
      expect(got, contains('/vision/markers'));
      expect(got, isNot(contains('/speech/recognized')));
    });

    test('ext gets /odom and /wheel_vel unless they are withheld; web always does', () async {
      final e = await esp32(hub);
      final w = await web(hub);
      final x = await ext(hub);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      await w.drain(0);
      await x.drain(0);
      hub.extWithheld = {'/wheel_vel'};
      e.send(pub('/esp32/wheel_vel', {'left': 0.1, 'right': 0.1, 'dt': 0.1}));
      var got = topics(await x.drain());
      expect(got, contains('/odom'));
      expect(got, isNot(contains('/wheel_vel')));
      expect(topics(await w.drain()), containsAll(['/odom', '/wheel_vel']));

      hub.extWithheld = {'/odom'};
      e.send(pub('/esp32/wheel_vel', {'left': 0.1, 'right': 0.1, 'dt': 0.1}));
      got = topics(await x.drain());
      expect(got, contains('/wheel_vel'));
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
    e.send(pub('/esp32/config_url', {'data': 'http://127.0.0.1:${device.port}'}));
    await e.drain(100);
    final (status, text) = await call('POST', '/devices/esp32/config', '{"a":1}');
    expect(status, 200);
    expect(jsonDecode(text), {'method': 'POST', 'path': '/config', 'body': '{"a":1}'});
    expect((await call('GET', '/devices/robot/x')).$1, 404);
    client.close();
    await device.close(force: true);
  });
}
