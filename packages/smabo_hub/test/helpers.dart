import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:smabo_hub/smabo_hub.dart';

/// A test client: every frame it receives lands in [inbox].
class TestWs {
  TestWs._(this.ws) {
    _sub = ws.listen((d) {
      if (d is String) inbox.add((jsonDecode(d) as Map).cast<String, dynamic>());
    }, onDone: () => closed.complete());
  }
  final WebSocket ws;
  final List<Map<String, dynamic>> inbox = [];
  final closed = Completer<void>();
  late final StreamSubscription _sub;

  static Future<TestWs> connect(int port) async => TestWs._(await WebSocket.connect('ws://127.0.0.1:$port/'));

  void send(Map<String, dynamic> frame) => ws.add(jsonEncode(frame));

  /// Frames received in the next [ms] milliseconds (and before), then cleared.
  Future<List<Map<String, dynamic>>> drain([int ms = 150]) async {
    await Future<void>.delayed(Duration(milliseconds: ms));
    final out = List<Map<String, dynamic>>.of(inbox);
    inbox.clear();
    return out;
  }

  /// The first frame (waits up to 2 s).
  Future<Map<String, dynamic>> next() async {
    for (var i = 0; i < 100 && inbox.isEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    return inbox.removeAt(0);
  }

  Future<void> close() async {
    await ws.close();
    await _sub.cancel();
  }
}

Future<Hub> startHub({WebFiles? web}) async {
  final hub = Hub(web: web, log: (_) {});
  await hub.start(address: '127.0.0.1', port: 0);
  return hub;
}

Future<TestWs> esp32(Hub hub) async {
  final c = await TestWs.connect(hub.port);
  c.send({'op': 'advertise', 'topic': '/esp32/wheel_vel', 'type': 'smabo_interfaces/msg/WheelVel'});
  c.send({'op': 'subscribe', 'topic': '/cmd_vel', 'type': 'geometry_msgs/msg/Twist'});
  return c;
}

Future<TestWs> web(Hub hub) async {
  final c = await TestWs.connect(hub.port);
  c.send({'op': 'advertise', 'topic': '/web/cmd_vel', 'type': 'geometry_msgs/msg/Twist'});
  return c;
}

Future<TestWs> app(Hub hub) async {
  final c = await TestWs.connect(hub.port);
  c.send({'op': 'subscribe', 'topic': '/expression', 'type': 'std_msgs/msg/String'});
  return c;
}

Future<TestWs> ext(Hub hub) async {
  final c = await TestWs.connect(hub.port);
  c.send({'op': 'advertise', 'topic': '/ext/vision/detections', 'type': 'vision_msgs/msg/Detection2DArray'});
  return c;
}

Map<String, dynamic> pub(String topic, Object msg) => {'op': 'publish', 'topic': topic, 'msg': msg};

List<String> topics(List<Map<String, dynamic>> frames) =>
    [for (final f in frames) if (f['op'] == 'publish') f['topic'] as String];

List<Map<String, dynamic>> info(List<Map<String, dynamic>> frames) => [
      for (final f in frames)
        if (f['topic'] == '/server/info') (jsonDecode((f['msg'] as Map)['data'] as String) as Map).cast<String, dynamic>()
    ];

const twist = {
  'linear': {'x': 0.2, 'y': 0, 'z': 0},
  'angular': {'x': 0, 'y': 0, 'z': 0}
};
