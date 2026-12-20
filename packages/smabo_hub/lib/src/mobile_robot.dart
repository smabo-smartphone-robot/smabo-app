/// The mobile robot (`/mobile_robot_info`): whether it drives, how fast, and what
/// tells how it moves.
///
/// Whatever drives the robot or works out where it is (the LLM's tools, the
/// odometry here and in smabo-ros, smabo-web) reads this, not the settings of
/// the device that drives the motors, so that device can change. Units: m, rad, s.
///
/// The hub makes it from the ESP32's `/config`; a device that sends its own
/// (`/esp32/mobile_robot_info`) is taken at its word.
library;

import 'obstacles.dart';

class MobileRobot {
  const MobileRobot({
    this.enabled = true,
    this.measured = false,
    this.maxLinear,
    this.maxAngular,
    this.wheelSeparation,
    this.wheelRadius,
    this.odomFrame,
    this.baseFrame,
    this.covariance = const {},
    this.size,
  });

  /// It takes `/cmd_vel` now.
  final bool enabled;

  /// How far it really moved is measured (`/wheel_vels` or its own `/odom`).
  final bool measured;

  /// Its speed limits, when known (m/s, rad/s).
  final double? maxLinear, maxAngular;

  /// For a base with a left and a right wheel: to work out `/odom` from `/wheel_vels`.
  final double? wheelSeparation, wheelRadius;

  /// What that `/odom` says: its frames and how sure it is.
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
        if (wheelSeparation != null) 'wheel_separation': wheelSeparation,
        if (wheelRadius != null) 'wheel_radius': wheelRadius,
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
        wheelSeparation: _positive(raw['wheel_separation']),
        wheelRadius: _positive(raw['wheel_radius']),
        odomFrame: _text(raw['odom_frame']),
        baseFrame: _text(raw['base_frame']),
        covariance: _variances(raw['covariance']),
        size: BodySize.parse(raw),
      );

  /// From the ESP32's settings: two wheels, measured when they have encoders.
  static MobileRobot fromEsp32(Map cfg) {
    final modes = _map(cfg['modes']), dc = _map(cfg['dc']), enc = _map(cfg['encoder']);
    final encoders = modes['encoder_drive'] == true;
    return MobileRobot(
      enabled: encoders || modes['dc_drive'] == true,
      measured: encoders,
      maxLinear: _positive(dc['max_linear']),
      maxAngular: _positive(dc['max_angular']),
      wheelSeparation: _positive(dc['wheel_separation']),
      wheelRadius: _positive(dc['wheel_radius']),
      odomFrame: _text(enc['odom_frame']),
      baseFrame: _text(enc['base_frame']),
      covariance: _variances(enc['covariance']),
      size: BodySize.parse(cfg['body']),
    );
  }

  static Map _map(Object? v) => v is Map ? v : const {};

  /// The OdomCovariance fields that are told (0: not told).
  static Map _variances(Object? v) => {
        for (final k in const ['pose_xx', 'pose_yy', 'pose_aa', 'twist_vv', 'twist_ww'])
          if (_positive(_map(v)[k]) case final n?) k: n,
      };
  static double? _positive(Object? v) => v is num && v > 0 ? v.toDouble() : null;
  static String? _text(Object? v) => v is String && v.isNotEmpty ? v : null;
}
