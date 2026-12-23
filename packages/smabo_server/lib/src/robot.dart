/// The robot as one, put together from the devices that make it up.
///
/// A device is any connection that says what it is of the robot: its joints
/// (`/joint_info`), how it drives (`/mobile_robot_info`), where its distance
/// sensors sit (`/sensor_info`) or its cameras (`/cameras`). There may be several (a microcontroller with the wheels,
/// a program on a PC with an arm): theirs are put together and sent out under
/// the same names, and each is forgotten when it leaves.
///
/// The server uses `/odom`, `/joint_states`, `/scan` and `/range` for
/// its own work (the LLM's tools, which parts answer) from devices only. It works out
/// no `/odom`: the device that drives sends its own (smabo-mcu integrates it). The same
/// topics from a program that did not say what it is are handed on and nothing more.
library;

import 'conn.dart';
import 'frames.dart' as frames;
import 'joints.dart';
import 'llm/tools.dart';
import 'mobile_robot.dart';
import 'obstacles.dart';
import 'parts.dart';
import 'router.dart';

/// What one connection said it is of the robot.
class Device {
  JointList? joints;
  MobileRobot? mobile;

  /// Where its distance sensors sit; null: it did not say.
  List<Mount>? sensors;

  /// Its cameras (smabo_interfaces/Camera); null: it did not say.
  List<Map<String, dynamic>>? cameras;

  /// Which of its parts have sent data.
  final PartsSeen parts = PartsSeen();

  /// Where it says the robot is (its own `/odom`), instead of the server working it out.
  (double, double, double)? pose;
}

class Robot {
  Robot(this._router, this._tools, this.log) {
    _router
      ..on('/joint_info', (c, m, _) => _describe(c, '/joint_info', JointList.parse(m), (d, v) => d.joints = v))
      ..on('/mobile_robot_info',
          (c, m, _) => _describe(c, '/mobile_robot_info', MobileRobot.parse(m), (d, v) {
            d.mobile = v;
            if (!v.measured) d.parts.forgetWheels();
          }))
      ..on('/sensor_info', (c, m, _) => _describe(c, '/sensor_info', Mount.parse(m), (d, v) => d.sensors = v))
      ..on('/cameras', (c, m, _) => _describe(c, '/cameras', _cameras(m), (d, v) => d.cameras = v))
      ..on('/joint_states', (c, m, _) => _data(c, (d) => _onJointStates(d, m)))
      ..on('/scan', (c, m, _) => _data(c, (_) => _onScan(c, m)))
      ..on('/range', (c, m, _) => _data(c, (_) => _tools.obstacles.onRange(c, m)))
      ..on('/odom', (c, m, _) => _data(c, (d) => _onOdom(d, m)))
      ..onLeave(_left);
  }

  final Router _router;
  final ToolExecutor _tools;
  final void Function(String) log;

  /// In the order they said what they are: of two with the same, the first counts.
  final Map<Conn, Device> _devices = {};
  Conn? _driver; // the one that drives
  bool get connected => _devices.isNotEmpty;
  bool has(Conn c) => _devices.containsKey(c);

  /// Where the devices' REST APIs are.
  Iterable<String> get urls => [for (final c in _devices.keys) if (c.url != null) c.url!];

  // ── what the devices are ────────────────────────────────────────────────
  /// The cameras of a `/cameras`; null when it is not one. Those without a name are left out.
  static List<Map<String, dynamic>>? _cameras(Map raw) {
    final list = raw['cameras'];
    if (list is! List) return null;
    return [
      for (final c in list)
        if (c is Map && c['name'] is String && (c['name'] as String).isNotEmpty) c.cast<String, dynamic>()
    ];
  }

  /// Every device's cameras; of two with the same name, the first counts.
  List<Map<String, dynamic>> get cameras {
    final out = <String, Map<String, dynamic>>{};
    for (final d in _devices.values) {
      for (final c in d.cameras ?? const <Map<String, dynamic>>[]) {
        out.putIfAbsent(c['name'] as String, () => c);
      }
    }
    return out.values.toList();
  }

  /// Not handed on as it is: put together with the others' ([_changed]).
  bool _describe<T extends Object>(Conn c, String topic, T? said, void Function(Device, T) set) {
    if (said == null) {
      log('$topic from ${c.name}: not in the form of $topic; ignored');
      return false;
    }
    final isNew = !_devices.containsKey(c);
    set(_devices[c] ??= Device(), said);
    if (isNew) {
      log('${c.name} is a device of the robot');
      _router.changed();
    }
    _changed();
    return false;
  }

  void _left(Conn c) {
    if (_devices.remove(c) == null) return;
    log('${c.name}: its part of the robot is gone');
    if (_devices.isEmpty) _tools.motion.onRobotGone();
    _tools.senses.onDeviceGone(c);
    _tools.obstacles.onDeviceGone(c);
    _changed();
  }

  void _changed() {
    final motion = _tools.motion;
    final driver = _devices.entries.where((e) => e.value.mobile?.enabled == true).firstOrNull ??
        _devices.entries.where((e) => e.value.mobile != null).firstOrNull;
    if (!identical(driver?.key, _driver) && _driver != null && motion.driving) {
      motion.abort(ToolReason.noRobot); // the one that was driving
    }
    _driver = driver?.key;
    final mobile = driver?.value.mobile;
    final lists = [for (final d in _devices.values) if (d.joints != null) d.joints!];
    final joints = lists.isEmpty ? null : JointList.merge(lists);
    final mounts = {for (final e in _devices.entries) if (e.value.sensors != null) e.key: e.value.sensors!};
    motion
      ..onJoints(joints ?? const JointList([], enabled: false))
      ..onMobileRobot(mobile);
    _tools.obstacles.onMounts(mounts);
    final cams = cameras;
    _tools.cameras = [for (final c in cams) c['name'] as String];
    void say(String topic, Map<String, dynamic>? info) =>
        _router.keep(topic, info == null ? null : frames.pub(topic, info));
    say('/joint_info', joints?.toJson());
    say('/mobile_robot_info', mobile?.toJson());
    say('/sensor_info', mounts.isEmpty ? null : {'sensors': [for (final l in mounts.values) for (final m in l) m.toJson()]});
    say('/cameras', _devices.values.every((d) => d.cameras == null) ? null : {'cameras': cams});
  }

  // ── what they measure ───────────────────────────────────────────────────
  /// Data of the robot: used when a device sent it, handed on in any case.
  bool _data(Conn c, void Function(Device) use) {
    final d = _devices[c];
    if (d != null) use(d);
    return true;
  }

  void _onScan(Conn c, Map msg) {
    _tools.senses.onScan(c, msg);
    _tools.obstacles.onScan(c, msg);
  }

  void _onOdom(Device d, Map msg) {
    final pose = frames.poseOf(msg);
    if (pose == null) return;
    d.pose = pose;
    _tools.motion.onOdom(pose);
  }

  /// The joints, and which of its wheels turn (get_status): its own `/odom` tells where it is.
  void _onJointStates(Device d, Map msg) {
    _tools.motion.onJointStates(msg);
    d.parts.onJointStates(msg, d.mobile?.wheelJoints ?? const []);
  }

  /// Where a device itself says the robot is.
  (double, double, double)? get _ownPose =>
      _devices.values.map((d) => d.pose).whereType<(double, double, double)>().firstOrNull;

  // ── for get_status ──────────────────────────────────────────────────────
  /// [status]: a device's `GET /status`, when it has one.
  Map<String, dynamic> inWords(Map? status) {
    if (!connected) return const {};
    final motion = _tools.motion;
    final own = _ownPose;
    final driver = _devices[_driver];
    double round(double v) => double.parse(v.toStringAsFixed(3));
    return {
      'parts': partsInWords(
        [for (final d in _devices.values) d.parts],
        sensors: {
          for (final d in _devices.values) for (final m in d.sensors ?? const <Mount>[]) m.name: false,
          for (final name in _tools.obstacles.sending) name: true,
        },
        wheels: driver?.mobile?.wheelJoints ?? const [],
        wheelSensors: driver?.mobile?.measured ?? false,
        servosSilent: motion.servoAngles.isNotEmpty && !motion.readsPositions,
        status: status,
      ),
      'parts_note': '${motion.readsPositions ? 'wheel motors' : 'servos and wheel motors'} send nothing back: '
          'whether they are plugged in cannot be told',
      'drive': motion.driveMode ?? 'unknown',
      if (!motion.turnsOnSpot) 'turns_on_spot': false,
      if (motion.movesSideways) 'moves_sideways': true,
      'servos_deg':
          motion.servosOn ? {for (final e in motion.servoAngles.entries) e.key: e.value?.round()} : 'off',
      if (motion.armStatus case final arms when arms.isNotEmpty) 'arms': arms,
      if (cameras case final cams when cams.isNotEmpty)
        'cameras': [
          for (final c in cams)
            {
              'name': c['name'],
              if (c['parent'] is String && (c['parent'] as String).isNotEmpty) 'on': c['parent'],
              if (motion.tipOf(c['parent']) case final tip?) 'on_tip_at_m': tip,
              if (c['depth'] == 'rgbd') 'measures_depth': true,
            }
        ],
      if (own case (final x, final y, final theta))
        'odometry': {'x_m': round(x), 'y_m': round(y), 'theta_rad': round(theta)},
    };
  }
}
