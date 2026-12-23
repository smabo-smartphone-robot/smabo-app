/// The mobile robot (`/mobile_robot_info`): whether it drives, how fast, and what
/// tells how it moves.
///
/// Whatever drives the robot or works out where it is (the LLM's tools, the
/// odometry in smabo-ros, smabo-web) reads this, not the settings of
/// the device that drives the motors, so that device can change. Units: m, rad, s.
///
/// The device that drives sends it.
library;

import 'obstacles.dart';

class MobileRobot {
  const MobileRobot({
    this.enabled = true,
    this.measured = false,
    this.maxLinear,
    this.maxAngular,
    this.maxLateral,
    this.minTurningRadius,
    this.wheelSeparation,
    this.wheelRadius,
    this.wheelJoints = const [],
    this.odomFrame,
    this.baseFrame,
    this.covariance = const {},
    this.size,
  });

  /// It takes `/cmd_vel` now.
  final bool enabled;

  /// How far it really moved is measured (its own `/odom`).
  final bool measured;

  /// Its speed limits, when known (m/s, rad/s).
  final double? maxLinear, maxAngular;

  /// How fast it moves sideways (m/s; `linear.y` of `/cmd_vel`); null: it does not.
  final double? maxLateral;

  /// The smallest circle it turns on (m); null: it turns on the spot. A car-like base has one.
  final double? minTurningRadius;

  /// For a base with a left and a right wheel (smabo-ros's `odom_source:=ros` works out `/odom` from the wheels' `/joint_states` with them).
  final double? wheelSeparation, wheelRadius;

  /// Its wheels in `/joint_states` (rad, rad/s), in the order of its drive; for
  /// two wheels, left then right. Empty: it sends none.
  final List<String> wheelJoints;

  /// What that `/odom` says: its frames and how sure it is (for smabo-ros too).
  final String? odomFrame, baseFrame;
  final Map covariance;

  /// How far it reaches, when known (else [BodySize.smabo] is used).
  final BodySize? size;

  /// The smabo_interfaces/MobileRobotInfo message (what is not known is left out).
  Map<String, dynamic> toJson() => {
        'enabled': enabled,
        'measured': measured,
        if (maxLinear != null) 'max_linear': maxLinear,
        if (maxAngular != null) 'max_angular': maxAngular,
        if (maxLateral != null) 'max_lateral': maxLateral,
        if (minTurningRadius != null) 'min_turning_radius': minTurningRadius,
        if (wheelSeparation != null) 'wheel_separation': wheelSeparation,
        if (wheelRadius != null) 'wheel_radius': wheelRadius,
        if (wheelJoints.isNotEmpty) 'wheel_joints': wheelJoints,
        if (odomFrame != null) 'odom_frame': odomFrame,
        if (baseFrame != null) 'base_frame': baseFrame,
        if (covariance.isNotEmpty) 'covariance': covariance,
        ...?size?.toJson(),
      };

  /// A device's own; null when it says nothing about driving.
  static MobileRobot? parse(Map raw) => raw['enabled'] is bool ? MobileRobot.fromJson(raw) : null;

  static MobileRobot fromJson(Map raw) => MobileRobot(
        enabled: raw['enabled'] == true,
        measured: raw['measured'] == true,
        maxLinear: _positive(raw['max_linear']),
        maxAngular: _positive(raw['max_angular']),
        maxLateral: _positive(raw['max_lateral']),
        minTurningRadius: _positive(raw['min_turning_radius']),
        wheelSeparation: _positive(raw['wheel_separation']),
        wheelRadius: _positive(raw['wheel_radius']),
        wheelJoints: [if (raw['wheel_joints'] case final List l) ...l.whereType<String>()],
        odomFrame: _text(raw['odom_frame']),
        baseFrame: _text(raw['base_frame']),
        covariance: _variances(raw['covariance']),
        size: BodySize.parse(raw),
      );

  static Map _map(Object? v) => v is Map ? v : const {};

  /// The OdomCovariance fields that are told (0: not told).
  static Map _variances(Object? v) => {
        for (final k in const ['pose_xx', 'pose_yy', 'pose_aa', 'twist_vv', 'twist_ww'])
          if (_positive(_map(v)[k]) case final n?) k: n,
      };
  /// Above 0 and not beyond what a robot in a room can be (m, m/s, rad/s).
  static double? _positive(Object? v) => v is num && v > 0 && v <= 100 ? v.toDouble() : null;
  static String? _text(Object? v) => v is String && v.isNotEmpty ? v : null;
}
