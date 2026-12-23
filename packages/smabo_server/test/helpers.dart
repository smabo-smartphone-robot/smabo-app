import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:smabo_server/smabo_server.dart';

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

  static Future<TestWs> connect(int port) async =>
      TestWs._(await WebSocket.connect('ws://127.0.0.1:$port'));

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

Future<Server> startServer({WebFiles? web}) async {
  final server = Server(web: web, log: (_) {});
  await server.start(address: '127.0.0.1', port: 0);
  return server;
}

/// The topics each kind of test client reads.
const reads = {
  'web': {
    '/odom', '/joint_states', '/scan', '/range', '/pong', '/speech_to_text', '/imu/data', '/gps/fix', '/vision/config', //
    '/vision/detections', '/vision/markers', '/webrtc/preview/offer', '/config', '/joint_info', '/mobile_robot_info',
    '/sensor_info', '/phone/config', '/speech/say/result', '/robot_face/expression/result', '/server/info',
    '/server/clients', '/llm/response',
  },
  'app': {
    '/robot_face/expression', '/robot_face/look_at', '/speech/say', '/camera/snapshot', '/webrtc/answer', //
    '/webrtc/preview', '/webrtc/preview/answer', '/webrtc/preview/ice_candidate', '/vision/config/set',
    '/joint_states', '/joint_info', '/server/info', '/server/clients',
  },
  'mcu': {'/cmd_vel', '/joint_trajectory', '/ping', '/server/info'},
  'ros': {
    '/cmd_vel', '/joint_trajectory', '/robot_face/expression', '/robot_face/look_at', '/speech/say', '/odom', //
    '/joint_states', '/joint_info', '/mobile_robot_info', '/sensor_info', '/scan', '/range', '/config',
    '/imu/data', '/gps/fix', '/speech_to_text', '/vision/detections', '/vision/markers', '/speech/audio',
    '/webrtc/offer', '/webrtc/ice_candidate', '/speech/say/result', '/robot_face/expression/result', '/phone/config',
    '/vision/config', '/server/info', '/tools/call', '/tools/cancel', '/tools/status', '/llm/response',
  },
};

/// Connects and asks for [topics].
Future<TestWs> join(Server server, Iterable<String> topics) async {
  final c = await TestWs.connect(server.port);
  for (final t in topics) {
    c.send({'op': 'subscribe', 'topic': t});
  }
  await Future<void>.delayed(const Duration(milliseconds: 20)); // the server has taken them
  return c;
}

/// One that takes the commands of the motors. It is no device until it says what it is (mcu_info.dart).
Future<TestWs> mcu(Server server) => join(server, reads['mcu']!);

/// An operating screen.
Future<TestWs> web(Server server) async {
  final c = await join(server, reads['web']!);
  c.send({'op': 'control', 'action': 'join'});
  return c;
}

/// The phone: it answers commands, and hears.
Future<TestWs> app(Server server) async {
  final c = await join(server, reads['app']!);
  for (final t in ['/speech/say/result', '/robot_face/expression/result', '/camera/snapshot/result', '/speech/audio']) {
    c.send({'op': 'advertise', 'topic': t});
  }
  await Future<void>.delayed(const Duration(milliseconds: 20));
  return c;
}

/// A program on a PC, e.g. smabo-ros.
Future<TestWs> ext(Server server) => join(server, reads['ros']!);

/// What a client says of itself.
Map<String, dynamic> hello(String name, {int port = 0}) =>
    pub('/hello', {'protocol': ServerTables.version, 'client': name, 'version': '1.0', if (port > 0) 'http_port': port});

Map<String, dynamic> pub(String topic, Object msg) => {'op': 'publish', 'topic': topic, 'msg': msg};

/// The topics among [frames], without who is connected.
List<String> topics(List<Map<String, dynamic>> frames) =>
    [
      for (final f in frames)
        if (f['op'] == 'publish' && !const {'/server/info', '/server/clients'}.contains(f['topic'])) f['topic'] as String
    ];

/// The last `/server/clients` among [frames].
List<Map> clients(List<Map<String, dynamic>> frames) =>
    ((frames.lastWhere((f) => f['topic'] == '/server/clients')['msg'] as Map)['clients'] as List).cast<Map>();

const twist = {
  'linear': {'x': 0.2, 'y': 0, 'z': 0},
  'angular': {'x': 0, 'y': 0, 'z': 0}
};

/// A `/odom` message: the robot at ([x], [y]) facing [yaw] (as smabo-mcu sends it).
Map<String, dynamic> odomAt(double x, double y, double yaw) => {
      'header': {'frame_id': 'odom'},
      'child_frame_id': 'base_link',
      'pose': {
        'pose': {
          'position': {'x': x, 'y': y, 'z': 0.0},
          'orientation': {'x': 0.0, 'y': 0.0, 'z': math.sin(yaw / 2), 'w': math.cos(yaw / 2)},
        }
      },
      'twist': {'twist': {'linear': {'x': 0.0}, 'angular': {'z': 0.0}}},
    };

/// The wheels' `/joint_states` (as smabo-mcu sends it): left and right at [left] and [right] m/s.
Map<String, dynamic> wheelsAt(double left, double right, {double radius = 0.03}) => {
      'header': {'frame_id': ''},
      'name': ['left_wheel_joint', 'right_wheel_joint'],
      'position': [0.0, 0.0],
      'velocity': [left / radius, right / radius],
    };
