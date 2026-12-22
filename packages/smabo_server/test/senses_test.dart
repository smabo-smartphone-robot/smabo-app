import 'dart:convert';
import 'dart:math' as math;

import 'package:smabo_server/smabo_server.dart';
import 'package:test/test.dart';

import 'helpers.dart';

Map<String, dynamic> vision(String mode, {bool enabled = true, Map<String, dynamic> more = const {}}) =>
    {'enabled': enabled, 'mode': mode, 'color': 'red', 'color_rgb': null, 'hfov_deg': 60.0, ...more};

Map<String, dynamic> det(String id, double cx, double cy, double w, double h) => {
      'bbox': {
        'center': {'position': {'x': cx, 'y': cy}, 'theta': 0.0},
        'size_x': w,
        'size_y': h,
      },
      'results': [
        {'hypothesis': {'class_id': id, 'score': 1.0}}
      ],
    };

Map<String, dynamic> found(List<Map<String, dynamic>> d) =>
    {'detections': d, 'source_img_width': 640, 'source_img_height': 480};

/// A LaserScan of [n] rays, [at]: robot angle in degrees (counter-clockwise, 0 = front) → metres.
Map<String, dynamic> scan(double? Function(double deg) at, {int n = 360, bool clockwise = false, double startDeg = 0}) {
  final step = (clockwise ? -1 : 1) * 360 / n;
  return {
    'angle_min': startDeg * math.pi / 180,
    'angle_increment': step * math.pi / 180,
    'range_min': 0.05,
    'range_max': 12.0,
    'ranges': [for (var i = 0; i < n; i++) at((((startDeg + i * step) % 360) + 360) % 360)],
  };
}

Map<String, dynamic> read(ToolResult r) {
  expect(r.ok, isTrue, reason: r.text);
  return (jsonDecode(r.content!) as Map).cast<String, dynamic>();
}

const server0 = 'a device';

void main() {
  var now = Duration.zero;
  late Senses s;
  setUp(() {
    now = Duration.zero;
    s = Senses(clock: () => now);
  });

  group('what the image processing finds', () {
    test('where each is, the largest first, with the angle as turn takes it', () {
      s.onVisionConfig(vision('aruco'));
      s.onDetections(found([det('3', 640, 240, 20, 20), det('7', 80, 40, 100, 100), det('9', 320, 240, 50, 50)]));
      final r = read(s.detections());
      expect(r['looking_for'], 'AR markers');
      final f = r['found'] as List;
      expect([for (final t in f) t['marker_id']], ['7', '9', '3']);
      expect(f[0]['in_picture'], 'top left');
      expect(f[0]['angle_deg'], greaterThan(0)); // left
      expect(f[1], {'marker_id': '9', 'in_picture': 'middle centre', 'angle_deg': 0, 'fills_percent': 0.8});
      expect(f[2]['angle_deg'], -30); // the right edge: half the field of view
    });

    test('nothing in the picture is an answer too', () {
      s.onVisionConfig(vision('color'));
      s.onDetections(found([]));
      final r = read(s.detections());
      expect(r['looking_for'], 'things of the colour red');
      expect(r['found'], isEmpty);
    });

    test('many small ones are cut, a long QR text too', () {
      s.onVisionConfig(vision('color'));
      s.onDetections(found([for (var i = 0; i < 14; i++) det('red', 10.0 * i, 10, 5, 5)]));
      final r = read(s.detections());
      expect(r['found'], hasLength(Senses.maxThings));
      expect(r['smaller_ones_left_out'], 4);
      s.onVisionConfig(vision('qr'));
      s.onDetections(found([det('x' * 1000, 10, 10, 5, 5)]));
      expect(((read(s.detections())['found'] as List).single['qr_text'] as String).length, 301);
    });

    test('off, old, changed or malformed: no answer', () {
      expect(s.detections().reason, ToolReason.visionOff);
      s.onVisionConfig(vision('aruco', enabled: false));
      expect(s.detections().reason, ToolReason.visionOff);
      s.onVisionConfig(vision('aruco'));
      expect(s.detections().reason, ToolReason.nothingFromCamera);
      s.onDetections(found([]));
      expect(s.detections().ok, isTrue);
      now = const Duration(seconds: 3);
      expect(s.detections().reason, ToolReason.nothingFromCamera);
      s.onDetections(found([]));
      s.onVisionConfig(vision('face'));
      expect(s.detections().reason, ToolReason.nothingFromCamera); // found under the old settings
      s.onDetections({'detections': 'x'});
      expect(s.detections().reason, ToolReason.nothingFromCamera);
      s.onDetections({'detections': [1, {'bbox': 2}, {'bbox': {'center': {}}}], 'source_img_width': 640, 'source_img_height': 480});
      expect(read(s.detections())['found'], isEmpty);
    });
  });

  group('the distances', () {
    double? room(double deg) => deg == 10 ? 0.4 : (deg == 90 ? 0.8 : (deg == 270 ? 1.5 : (deg > 150 && deg < 210 ? 0.0 : 3.0)));

    test('are the same whichever way the rays are listed', () {
      for (final m in [scan(room), scan(room, clockwise: true), scan(room, clockwise: true, startDeg: 90), scan(room, startDeg: -180)]) {
        s.onScan(server0, m);
        final r = read(s.distances());
        expect(r['nearest_m'], {
          'front': 0.4, 'front_left': 3.0, 'left': 0.8, 'back_left': 3.0, //
          'back': 'no_echo', 'back_right': 3.0, 'right': 1.5, 'front_right': 3.0,
        });
        expect(r['reaches_m'], 12.0);
      }
    });

    test('tell what was not measured, and leave out what is no reading', () {
      s.onScan(server0, {
        'angle_min': -0.3, 'angle_increment': 0.1, 'range_min': 0.1, 'range_max': 8.0,
        'ranges': [0.02, null, 9.5, 2.0, 1.234, 'x', 0], //
      });
      final near = read(s.distances())['nearest_m'] as Map;
      expect(near['front'], 1.23);
      expect(near['back'], 'not_measured');
    });

    test('old, gone or malformed: no answer', () {
      expect(s.hasScan, isFalse);
      expect(s.distances().reason, ToolReason.nothingFromLidar);
      final a = Object();
      s.onScan(a, scan((_) => 1));
      s.onDeviceGone(Object()); // another device
      expect(s.distances().ok, isTrue);
      now = const Duration(seconds: 3);
      expect(s.distances().reason, ToolReason.nothingFromLidar);
      s.onDeviceGone(a);
      expect(s.hasScan, isFalse);
      s.onScan(a, {'ranges': []});
      expect(s.distances().reason, ToolReason.nothingFromLidar);
    });
  });

  group('how the phone is held', () {
    // x to the right edge, y to the top edge, z out of the screen
    Map<String, dynamic> imu(double x, double y, double z, [double turn = 0]) => {
          'linear_acceleration': {'x': x, 'y': y, 'z': z},
          'angular_velocity': {'x': 0, 'y': turn, 'z': 0},
        };
    Map<String, dynamic> held(List<Map<String, dynamic>> samples) {
      now += const Duration(seconds: 5); // past what came before
      for (final m in samples) {
        now += const Duration(milliseconds: 10);
        s.onImu(m);
      }
      return read(s.posture());
    }

    test('which way the screen faces and which edge is up', () {
      const g = 9.81;
      final cases = <List<double>, (String, int, String?)>{
        [0, g, 0]: ('ahead', 0, 'top'),
        [g, 0, 0]: ('ahead', 0, 'right'),
        [0, -g, 0]: ('ahead', 0, 'bottom'),
        [-g, 0, 0]: ('ahead', 0, 'left'),
        [0, 0, g]: ('up (lying on its back)', 90, null),
        [0, 0, -g]: ('down (lying on its face)', -90, null),
        [g * math.cos(math.pi / 6), 0, g / 2]: ('ahead and up', 30, 'right'),
      };
      cases.forEach((a, want) {
        final r = held([for (var i = 0; i < 50; i++) imu(a[0], a[1], a[2])]);
        expect((r['screen_faces'], r['screen_up_deg'], r['upper_edge']), want);
        expect(r['movement'], 'still');
      });
      final r = held([imu(g * math.sin(0.35), g * math.cos(0.35), 0)]);
      expect((r['upper_edge'], r['leans_sideways_deg']), ('top', 20));
    });

    test('still, moving or shaken, over the last second only', () {
      expect(held([for (var i = 0; i < 50; i++) imu(0, 9.81, 0, 0.5)])['movement'], 'moving');
      expect(held([for (var i = 0; i < 50; i++) imu(0, 9.81, i.isEven ? 8 : -8)])['movement'], 'shaken or moved fast');
      expect(held([for (var i = 0; i < 300; i++) imu(0, 9.81, 0, i < 150 ? 5 : 0)])['movement'], 'still');
    });

    test('silent, falling or malformed: no answer', () {
      expect(s.posture().reason, ToolReason.nothingFromImu);
      s.onImu({'linear_acceleration': 1});
      s.onImu({'linear_acceleration': {'x': null, 'y': 0, 'z': 0}, 'angular_velocity': {'x': 0, 'y': 0, 'z': 0}});
      expect(s.hasImu, isFalse);
      s.onImu(imu(0, 0, 0));
      expect(s.posture().reason, ToolReason.nothingFromImu);
      now += const Duration(seconds: 2);
      s.onImu(imu(0, 9.81, 0));
      expect(s.posture().ok, isTrue);
      now += const Duration(seconds: 3);
      expect(s.posture().reason, ToolReason.nothingFromImu);
    });
  });

  test('the position: rounded, with its error and age; old or no fix is no answer', () {
    expect(s.location().reason, ToolReason.nothingFromGps);
    s.onGps({'latitude': 35.0, 'longitude': 135.0, 'status': {'status': -1}});
    s.onGps({'latitude': null, 'longitude': 135.0});
    expect(s.hasFix, isFalse);
    s.onGps({'latitude': 35.12345678, 'longitude': 135.0, 'position_covariance': [12.0], 'position_covariance_type': 1});
    now += const Duration(seconds: 7);
    expect(read(s.location()), {'latitude': 35.123457, 'longitude': 135.0, 'may_be_off_by_m': 4, 'measured_s_ago': 7});
    now += const Duration(seconds: 60);
    expect(s.location().reason, ToolReason.nothingFromGps);
    ['/vision/config', '/imu/data', '/gps/fix'].forEach(s.onGone);
    expect(s.hasFix, isFalse);
  });

  group('through the server', () {
    late Server server;
    setUp(() async => server = await startServer());
    tearDown(() => server.stop());
    Future<List<String>> names() async => [for (final t in await server.llm.tools.list()) t.name];
    Future<ToolResult> call(String n) => server.llm.tools.call(n, {}, caller: 'test');

    test('get_detections needs the camera permission and the image processing on', () async {
      final a = await app(server);
      a.send(pub('/vision/config', {'data': jsonEncode(vision('aruco', enabled: false))}));
      await a.drain();
      server.llm.tools.permissions.allowCamera = true;
      expect(await names(), isNot(contains(SenseTools.findings)));
      expect((await call(SenseTools.findings)).reason, ToolReason.visionOff);
      a.send(pub('/vision/config', {'data': jsonEncode(vision('aruco'))}));
      a.send(pub('/vision/detections', found([det('5', 320, 240, 50, 50)])));
      await a.drain();
      expect(await names(), contains(SenseTools.findings));
      expect((await call(SenseTools.findings)).text, contains('"marker_id":"5"'));
      final offered = await server.llm.tools.list();
      expect(server.llm.config.promptFor(offered), contains(LlmConfig.cameraRules['ja']!));
      server.llm.tools.permissions.allowCamera = false;
      expect(await names(), isNot(contains(SenseTools.findings)));
      expect((await call(SenseTools.findings)).reason, ToolReason.cameraNotAllowed);
      server.llm.tools.permissions.allowCamera = true;
      await a.close();
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect((await call(SenseTools.findings)).reason, ToolReason.visionOff);
    });

    test('get_posture is free to read, get_location needs its own permission', () async {
      final a = await app(server);
      a.send(pub('/imu/data', {
        'linear_acceleration': {'x': 0, 'y': 9.8, 'z': 0},
        'angular_velocity': {'x': 0, 'y': 0, 'z': 0},
      }));
      a.send(pub('/gps/fix', {'latitude': 35.0, 'longitude': 135.0, 'status': {'status': 0}}));
      await a.drain();
      expect(await names(), allOf(contains(SenseTools.posture), isNot(contains(SenseTools.location))));
      expect((await call(SenseTools.posture)).text, contains('"upper_edge":"top"'));
      expect((await call(SenseTools.location)).reason, ToolReason.locationNotAllowed);
      expect(await server.llm.changePermissions({'allow_location': 'yes'}), isNotNull);
      expect(await server.llm.changePermissions({'allow_location': true}), isNull);
      expect(server.llm.tools.permissions.toJson()['allow_location'], isTrue);
      expect(await names(), contains(SenseTools.location));
      expect((await call(SenseTools.location)).text, contains('"latitude":35.0'));
      await a.close();
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(await names(), allOf(isNot(contains(SenseTools.posture)), isNot(contains(SenseTools.location))));
    });

    test('get_distances while a device with a LiDAR is connected, also over MCP', () async {
      expect(await names(), isNot(contains(SenseTools.distances)));
      final e = await mcu(server);
      e.send(pub('/sensor_info', {'sensors': [{'name': 'lidar'}]}));
      e.send(pub('/scan', scan((_) => 2)));
      await e.drain();
      expect(await names(), contains(SenseTools.distances)); // moving is not allowed: reading is
      final prompt = server.llm.config.promptFor(await server.llm.tools.list());
      expect(prompt, contains(LlmConfig.senseRules['ja']!));
      expect(prompt, isNot(contains(LlmConfig.cameraRules['ja']!)));
      final list = await server.llm.mcp.rpc({'id': 1, 'method': 'tools/list'});
      final tool = ((list!['result'] as Map)['tools'] as List).firstWhere((t) => t['name'] == SenseTools.distances);
      expect(tool['annotations'], {'readOnlyHint': true});
      final r = await server.llm.mcp.rpc({'id': 2, 'method': 'tools/call', 'params': {'name': SenseTools.distances}});
      expect(((r!['result'] as Map)['content'] as List).single['text'], contains('"front":2.0'));
      await e.close();
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(await names(), isNot(contains(SenseTools.distances)));
    });
  });
}
