/// The robot as one, put together from the devices that make it up.
///
/// A device is any connection that says what it is of the robot: its joints
/// (`/joint_info`), how it drives (`/mobile_robot_info`) or where its distance
/// sensors sit (`/sensor_info`). There may be several (a microcontroller with the wheels,
/// a program on a PC with an arm): theirs are put together and sent out under
/// the same names, and each is forgotten when it leaves.
///
/// The server uses `/wheel_vels`, `/odom`, `/joint_states`, `/scan` and `/range` for
/// its own work (the odometry, the LLM's tools) from devices only. The same
/// topics from a program that did not say what it is are handed on and nothing more.
library;

import 'conn.dart';
import 'frames.dart' as frames;
import 'joints.dart';
import 'llm/tools.dart';
import 'mobile_robot.dart';
import 'obstacles.dart';
import 'odometry.dart';
import 'parts.dart';
import 'router.dart';

/// What one connection said it is of the robot.
class Device {
  JointList? joints;
  MobileRobot? mobile;

  /// Where its distance sensors sit; null: it did not say.
  List<Mount>? sensors;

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
      ..on('/joint_states', (c, m, _) => _data(c, (_) => _tools.motion.onJointStates(m)))
      ..on('/scan', (c, m, _) => _data(c, (_) => _onScan(c, m)))
      ..on('/range', (c, m, _) => _data(c, (_) => _tools.obstacles.onRange(c, m)))
      ..on('/odom', (c, m, _) => _data(c, (d) => _onOdom(d, m)))
      ..on('/wheel_vels', (c, m, _) => _data(c, (d) => _onWheels(c, d, m)))
      ..onLeave(_left);
  }

  final Router _router;
  final ToolExecutor _tools;
  final void Function(String) log;

  /// In the order they said what they are: of two with the same, the first counts.
  final Map<Conn, Device> _devices = {};
  Conn? _driver; // the one that drives
  final odom = Odometry();

  /// Off: no `/odom` is made of `/wheel_vels` (a program outside may do it itself).
  bool odomEnabled = true;

  bool get connected => _devices.isNotEmpty;
  bool has(Conn c) => _devices.containsKey(c);

  /// Where the devices' REST APIs are.
  Iterable<String> get urls => [for (final c in _devices.keys) if (c.url != null) c.url!];

  // ── what the devices are ────────────────────────────────────────────────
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
    if (mobile != null) odom.robot = mobile;
    _tools.obstacles.onMounts(mounts);
    void say(String topic, Map<String, dynamic>? info) =>
        _router.keep(topic, info == null ? null : frames.pub(topic, info));
    say('/joint_info', joints?.toJson());
    say('/mobile_robot_info', mobile?.toJson());
    say('/sensor_info', mounts.isEmpty ? null : {'sensors': [for (final l in mounts.values) for (final m in l) m.toJson()]});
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

  void _onWheels(Conn c, Device d, Map msg) {
    d.parts.onWheelVel(msg);
    if (_ownPose != null || (_driver != null && !identical(_driver, c))) return;
    double n(Object? v) => v is num ? v.toDouble() : 0.0;
    final r = odom.integrate(n(msg['left']), n(msg['right']), n(msg['dt']));
    if (r == null) return;
    _tools.motion.onOdom((r.x, r.y, r.theta));
    if (odomEnabled) _router.send('/odom', frames.odom(r), from: c);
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
    final (x, y, theta) = own ?? (odom.x, odom.y, odom.theta);
    double round(double v) => double.parse(v.toStringAsFixed(3));
    return {
      'parts': partsInWords(
        [for (final d in _devices.values) d.parts],
        sensors: {
          for (final d in _devices.values) for (final m in d.sensors ?? const <Mount>[]) m.name: false,
          for (final name in _tools.obstacles.sending) name: true,
        },
        wheelSensors: own != null ? null : _devices[_driver]?.mobile?.measured,
        servosSilent: motion.servoAngles.isNotEmpty && !motion.readsPositions,
        status: status,
      ),
      'parts_note': '${motion.readsPositions ? 'wheel motors' : 'servos and wheel motors'} send nothing back: '
          'whether they are plugged in cannot be told',
      'drive': motion.driveMode ?? 'unknown',
      'servos_deg':
          motion.servosOn ? {for (final e in motion.servoAngles.entries) e.key: e.value?.round()} : 'off',
      if (motion.armStatus case final arms when arms.isNotEmpty) 'arms': arms,
      if (odomEnabled || own != null) 'odometry': {'x_m': round(x), 'y_m': round(y), 'theta_rad': round(theta)},
    };
  }
}
