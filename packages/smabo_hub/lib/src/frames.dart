/// rosbridge JSON frames the hub sends (port of the earlier Python server's frames.py).
library;

import 'dart:convert';
import 'dart:math' as math;

import 'odometry.dart';

/// `builtin_interfaces/Time` for now (wall clock).
Map<String, int> stamp([DateTime? now]) {
  final us = (now ?? DateTime.now()).microsecondsSinceEpoch;
  return {'sec': us ~/ 1000000, 'nanosec': (us % 1000000) * 1000};
}

/// A rosbridge `publish` frame.
String pub(String topic, Map<String, dynamic> msg) =>
    jsonEncode({'op': 'publish', 'topic': topic, 'msg': msg});

/// Connection notice for smabo-web, e.g. ESP32 connected (total=1).
String notice(String source, String event, int total) =>
    jsonEncode({'op': 'notice', 'source': source, 'event': event, 'total': total});

/// `msg.data` of a std_msgs/String publish frame, parsed as a JSON object.
///
/// rosbridge clients send the JSON as a string; some send the object itself.
/// Anything else gives `{}`.
Map<String, dynamic> dataJson(Map<String, dynamic> frame) {
  final msg = frame['msg'];
  Object? raw = msg is Map ? msg['data'] : null;
  if (raw is String) {
    try {
      raw = jsonDecode(raw);
    } on FormatException {
      return {};
    }
  }
  return raw is Map ? raw.cast<String, dynamic>() : {};
}

/// `/odom` (nav_msgs/Odometry) publish frame from [Odometry.integrate] values.
String odom(OdomResult r) {
  final qz = math.sin(r.theta / 2.0);
  final qw = math.cos(r.theta / 2.0);
  return pub('/odom', {
    'header': {'stamp': stamp(), 'frame_id': r.odomFrame},
    'child_frame_id': r.baseFrame,
    'pose': {
      'pose': {
        'position': {'x': r.x, 'y': r.y, 'z': 0.0},
        'orientation': {'x': 0.0, 'y': 0.0, 'z': qz, 'w': qw},
      },
      'covariance': buildPoseCovariance(r.cov),
    },
    'twist': {
      'twist': {
        'linear': {'x': r.vx, 'y': 0.0, 'z': 0.0},
        'angular': {'x': 0.0, 'y': 0.0, 'z': r.wz},
      },
      'covariance': buildTwistCovariance(r.cov),
    },
  });
}

/// Where a `/odom` message says the robot is (x, y, heading), or null.
(double, double, double)? poseOf(Map msg) {
  final pose = msg['pose'] is Map ? (msg['pose'] as Map)['pose'] : null;
  if (pose is! Map || pose['position'] is! Map || pose['orientation'] is! Map) return null;
  double n(Object? v) => v is num ? v.toDouble() : 0.0;
  final p = pose['position'] as Map, q = pose['orientation'] as Map;
  final (x, y, z, w) = (n(q['x']), n(q['y']), n(q['z']), n(q['w']));
  return (n(p['x']), n(p['y']), math.atan2(2 * (w * z + x * y), 1 - 2 * (y * y + z * z)));
}

/// A zero `/cmd_vel` (stops the robot).
String stopFrame() => twist(0, 0);

/// `/cmd_vel`: forward speed (m/s) and turning speed (rad/s, positive to the left).
String twist(double forward, double turn) => pub('/cmd_vel', {
      'linear': {'x': forward, 'y': 0.0, 'z': 0.0},
      'angular': {'x': 0.0, 'y': 0.0, 'z': turn},
    });

/// `/servo/command`: one joint to [rad], now.
String servo(String joint, double rad) => servos({joint: rad});

/// `/servo/command`: several joints, now.
String servos(Map<String, double> to) => pub('/servo/command', {
      'joint_names': to.keys.toList(),
      'points': [
        {
          'positions': to.values.toList(),
          'time_from_start': {'sec': 0, 'nanosec': 0}
        }
      ],
    });
