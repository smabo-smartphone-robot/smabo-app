import 'dart:convert';
import 'dart:math' as math;

import 'package:vector_math/vector_math_64.dart' as vm;

import '../models/phone_config.dart' show appVersion;
import 'protocol.g.dart';

// rosbridge-compatibility layer.
//
// This is the ONLY place in the app that knows about ROS message shapes. The
// app does not run or depend on ROS; it just sends/receives WebSocket JSON.
// These builders/parsers produce payloads whose structure matches standard ROS
// messages so that, if a `rosbridge_suite` bridge is placed in front of an
// endpoint, the data interoperates unchanged. Nothing here imports a ROS
// library — it is plain JSON shaping.

/// Topic names exchanged with the server.
///
/// This app is a sensor + face peripheral: it publishes its phone sensors and
/// renders the face. All robot driving / arm control lives in smabo-web, not
/// here.
///
///   - [lookAt] is received (eye-follow target, geometry_msgs/PoseStamped shape).
///   - [speechRecognized] is published (the text recognised on the phone), or
///     [speechAudio] (the recorded utterance, when the audio is chosen to be
///     sent outside, for speech recognition there).
///   - [speechSay] is received (text to read aloud, std_msgs/String shape).
///   - [faceExpression] is received (expression name, std_msgs/String shape).
///   - [imu] / [gps] are published (sensors). The camera is streamed over
///     WebRTC (see services/webrtc_service.dart), not as a ROS topic here.
class RosTopics {
  // --- server: face / voice ---
  static const lookAt = '/look_at';
  static const speechRecognized = '/speech/recognized';
  static const speechSay = '/speech/say';

  /// Recorded utterance sent outside (audio_common_msgs/AudioData:
  /// `{data: <base64 WAV>}`); a program outside the phone may recognise it
  /// and publish the text on [speechRecognized].
  static const speechAudio = '/speech/audio';

  /// The facial expression to show, by name (ignoring case), received from
  /// the server (std_msgs/String shape: `{data: "Angry"}`).
  static const faceExpression = '/expression';

  // --- server: sensors ---
  static const imu = '/imu/data';
  static const gps = '/gps/fix';

  // --- settings (REST /config on the phone, port 8081) ---
  /// The phone's settings tree as JSON (std_msgs/String), after every change.
  static const phoneConfig = '/phone/config';

  /// `http://<phone ip>:8081`, the REST settings API (std_msgs/String, every 5 s).
  static const phoneConfigUrl = '/phone/config_url';

  // --- protocol check ---
  /// Sent once per connect: `{"protocol", "client", "version"}` (std_msgs/String).
  static const hello = '/hello';

  /// The server's `{"protocol", "server", "version"}` (std_msgs/String).
  static const serverInfo = '/server/info';
}

/// What the app exchanges with the server, and how it introduces itself.
///
/// The server (smabo_hub, inside this app) serves `ws://<server>:9090/` with
/// a rosbridge handshake: on connect the app advertises what it
/// publishes and subscribes to what it reads, then publishes with the `/app`
/// source prefix (the server strips it). The tables are generated from
/// smabo-protocol (protocol.g.dart).
class RosProtocol {
  static const sourcePrefix = ProtocolTables.sourcePrefix;

  /// smabo-app's protocol number for these tables; sent on [RosTopics.hello]
  /// and compared with the server's [RosTopics.serverInfo].
  static const version = ProtocolTables.version;

  /// Canonical topics the app publishes (sent as `/app<topic>`), with types.
  static const publish = ProtocolTables.publish;

  /// Canonical topics the app reads, with types.
  static const subscribe = ProtocolTables.subscribe;

  /// The `/hello` message body.
  static Map<String, dynamic> helloMsg() => {
        'data': jsonEncode(
            {'protocol': version, 'client': 'smabo-app', 'version': appVersion}),
      };

  /// A warning when `/server/info` names another protocol number, else null.
  /// Whether a program outside the phone (an extension) is connected:
  /// `/server/info` `ext`.
  static bool serverInfoExtension(Map<String, dynamic> msg) {
    try {
      final info = jsonDecode(msg['data'] as String);
      return info is Map && info['ext'] == true;
    } catch (_) {
      return false;
    }
  }

  static String? serverInfoWarning(Map<String, dynamic> msg) {
    final raw = msg['data'];
    if (raw is! String) return null;
    Object? info;
    try {
      info = jsonDecode(raw);
    } on FormatException {
      return null;
    }
    if (info is! Map || info['protocol'] is! int) return null;
    final protocol = info['protocol'] as int;
    if (protocol == version) return null;
    return '${info['server'] ?? 'server'} ${info['version'] ?? '?'} speaks protocol '
        '$protocol; smabo-app $appVersion speaks $version. Update the older one.';
  }
}

/// A ROS time `{sec, nanosec}` from a wall-clock time.
Map<String, dynamic> rosTime(DateTime t) {
  final us = t.microsecondsSinceEpoch;
  return {
    'sec': us ~/ 1000000,
    'nanosec': (us % 1000000) * 1000,
  };
}

/// A ROS time `{sec, nanosec}` from the current wall clock.
Map<String, dynamic> rosTimeNow() => rosTime(DateTime.now());

/// A `std_msgs/Header` with the given frame, stamped [stamp] (default: now).
Map<String, dynamic> rosHeader(String frameId, {DateTime? stamp}) {
  return {'stamp': rosTime(stamp ?? DateTime.now()), 'frame_id': frameId};
}

/// Builders and parsers for the ROS message bodies exchanged with the server.
///
/// Every method maps directly onto standard ROS message definitions, so the
/// output is interoperable with `rosbridge_suite`.
class RosMessages {
  // ---------------------------------------------------------------------- //
  // std_msgs/String  ← /speech/say  (text to read aloud, in)
  //                  ← /expression  (expression name, in)
  // ---------------------------------------------------------------------- //
  /// Extract the text from a std_msgs/String (`/speech/say`, `/expression`).
  static String? parseString(Map<String, dynamic> msg) {
    final d = msg['data'];
    return d is String ? d : null;
  }

  // ---------------------------------------------------------------------- //
  // geometry_msgs/PoseStamped (or Pose) ← /look_at  (eye-follow target)
  // ---------------------------------------------------------------------- //
  /// Parse a look-at target into a normalized 2D gaze direction.
  ///
  /// Accepts either a `geometry_msgs/PoseStamped` (`{header, pose:{...}}`) or a
  /// bare `geometry_msgs/Pose`. The position's x/y/z are interpreted as a
  /// direction in the robot frame (REP-103: x forward, y left, z up) and
  /// projected to a screen gaze vector where +x(right) follows -y, and
  /// +y(down) follows -z.
  static GazeTarget? parseLookAt(Map<String, dynamic> msg) {
    final pose = msg.containsKey('pose')
        ? msg['pose'] as Map<String, dynamic>?
        : msg;
    if (pose == null) return null;
    final pos = pose['position'] as Map<String, dynamic>?;
    if (pos == null) return null;
    final x = _toD(pos['x']); // forward
    final y = _toD(pos['y']); // left
    final z = _toD(pos['z']); // up

    // Project the (left, up) components relative to forward distance so a
    // closer/larger offset gives a larger gaze. Guard against a zero/negative
    // forward distance.
    final fwd = x.abs() < 0.05 ? 0.05 : x.abs();
    final gazeX = (-y / fwd).clamp(-1.0, 1.0); // screen right
    final gazeY = (-z / fwd).clamp(-1.0, 1.0); // screen down
    return GazeTarget(gazeX.toDouble(), gazeY.toDouble());
  }

  // ---------------------------------------------------------------------- //
  // sensor_msgs/Imu  → /imu/data
  // ---------------------------------------------------------------------- //
  /// Build a sensor_msgs/Imu from accelerometer (m/s^2), gyroscope (rad/s) and
  /// an orientation quaternion. Unknown covariances are left as zeros except a
  /// leading -1 sentinel is NOT used (we report the data we have).
  /// [stamp] is when the sample was measured (default: now).
  static Map<String, dynamic> imu({
    required vm.Quaternion orientation,
    required List<double> angularVelocity,
    required List<double> linearAcceleration,
    DateTime? stamp,
  }) {
    return {
      'header': rosHeader('imu_link', stamp: stamp),
      'orientation': {
        'x': orientation.x,
        'y': orientation.y,
        'z': orientation.z,
        'w': orientation.w,
      },
      'orientation_covariance': List<double>.filled(9, 0.0),
      'angular_velocity': {
        'x': angularVelocity[0],
        'y': angularVelocity[1],
        'z': angularVelocity[2],
      },
      'angular_velocity_covariance': List<double>.filled(9, 0.0),
      'linear_acceleration': {
        'x': linearAcceleration[0],
        'y': linearAcceleration[1],
        'z': linearAcceleration[2],
      },
      'linear_acceleration_covariance': List<double>.filled(9, 0.0),
    };
  }

  // ---------------------------------------------------------------------- //
  // sensor_msgs/NavSatFix  → /gps/fix
  // ---------------------------------------------------------------------- //
  static Map<String, dynamic> navSatFix({
    required double latitude,
    required double longitude,
    required double altitude,
    required double horizontalAccuracy,
  }) {
    final cov = horizontalAccuracy * horizontalAccuracy;
    return {
      'header': rosHeader('gps'),
      // status: STATUS_FIX=0, SERVICE_GPS=1
      'status': {'status': 0, 'service': 1},
      'latitude': latitude,
      'longitude': longitude,
      'altitude': altitude,
      'position_covariance': [
        cov, 0.0, 0.0,
        0.0, cov, 0.0,
        0.0, 0.0, cov,
      ],
      // COVARIANCE_TYPE_APPROXIMATED = 1
      'position_covariance_type': 1,
    };
  }

  static double _toD(dynamic v) {
    if (v is num) return v.toDouble();
    if (v is String) return double.tryParse(v) ?? 0.0;
    return 0.0;
  }
}

/// A normalized 2D gaze direction in screen space: x right, y down, each in
/// [-1, 1].
class GazeTarget {
  const GazeTarget(this.x, this.y);
  final double x;
  final double y;
}

/// Convert roll/pitch/yaw (radians) to a quaternion (ROS xyzw order).
vm.Quaternion quaternionFromEuler(double roll, double pitch, double yaw) {
  final cy = math.cos(yaw * 0.5);
  final sy = math.sin(yaw * 0.5);
  final cp = math.cos(pitch * 0.5);
  final sp = math.sin(pitch * 0.5);
  final cr = math.cos(roll * 0.5);
  final sr = math.sin(roll * 0.5);
  return vm.Quaternion(
    sr * cp * cy - cr * sp * sy, // x
    cr * sp * cy + sr * cp * sy, // y
    cr * cp * sy - sr * sp * cy, // z
    cr * cp * cy + sr * sp * sy, // w
  );
}
