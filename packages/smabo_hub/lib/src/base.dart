/// The robot's mobile base (`/base`): whether it drives, how fast, and what
/// tells how it moves.
///
/// Whatever drives the robot or works out where it is (the LLM's tools, the
/// odometry here and in smabo-ros, smabo-web) reads this, not the settings of
/// the device that drives the motors, so that device can change. Units: m, rad, s.
///
/// The hub makes it from the ESP32's `/config`; a device that sends its own
/// (`/esp32/base`) is taken at its word.
library;

import 'obstacles.dart';

class Base {
  const Base({
    this.on = true,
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
  final bool on;

  /// How far it really moved is measured (`/wheel_vel` or its own `/odom`).
  final bool measured;

  /// Its speed limits, when known (m/s, rad/s).
  final double? maxLinear, maxAngular;

  /// For a base with a left and a right wheel: to work out `/odom` from `/wheel_vel`.
  final double? wheelSeparation, wheelRadius;

  /// What that `/odom` says: its frames and how sure it is.
  final String? odomFrame, baseFrame;
  final Map covariance;

  /// How far it reaches, when known (else [BodySize.smabo] is used).
  final BodySize? size;

  Map<String, dynamic> toJson() => {
        'on': on,
        'measured': measured,
        if (maxLinear != null) 'max_linear': maxLinear,
        if (maxAngular != null) 'max_angular': maxAngular,
        if (wheelSeparation != null || wheelRadius != null)
          'wheels': {
            if (wheelSeparation != null) 'separation': wheelSeparation,
            if (wheelRadius != null) 'radius': wheelRadius,
          },
        if (odomFrame != null || baseFrame != null || covariance.isNotEmpty)
          'odom': {
            if (odomFrame != null) 'frame': odomFrame,
            if (baseFrame != null) 'base_frame': baseFrame,
            if (covariance.isNotEmpty) 'covariance': covariance,
          },
        if (size != null) 'size': size!.toJson(),
      };

  /// A device's own; null when it says nothing about driving.
  static Base? parse(Map raw) => raw['on'] is bool ? Base.fromJson(raw) : null;

  static Base fromJson(Map raw) {
    final wheels = _map(raw['wheels']), odom = _map(raw['odom']);
    return Base(
      on: raw['on'] == true,
      measured: raw['measured'] == true,
      maxLinear: _num(raw['max_linear']),
      maxAngular: _num(raw['max_angular']),
      wheelSeparation: _positive(wheels['separation']),
      wheelRadius: _positive(wheels['radius']),
      odomFrame: _text(odom['frame']),
      baseFrame: _text(odom['base_frame']),
      covariance: _map(odom['covariance']),
      size: BodySize.parse(raw['size']),
    );
  }

  /// From the ESP32's settings: two wheels, measured when they have encoders.
  static Base fromEsp32(Map cfg) {
    final modes = _map(cfg['modes']), dc = _map(cfg['dc']), enc = _map(cfg['encoder']);
    final encoders = modes['encoder_drive'] == true;
    return Base(
      on: encoders || modes['dc_drive'] == true,
      measured: encoders,
      maxLinear: _num(dc['max_linear']),
      maxAngular: _num(dc['max_angular']),
      wheelSeparation: _positive(dc['wheel_separation']),
      wheelRadius: _positive(dc['wheel_radius']),
      odomFrame: _text(enc['odom_frame']),
      baseFrame: _text(enc['base_frame']),
      covariance: _map(enc['covariance']),
      size: BodySize.parse(cfg['body']),
    );
  }

  static Map _map(Object? v) => v is Map ? v : const {};
  static double? _num(Object? v) => v is num ? v.toDouble() : null;
  static double? _positive(Object? v) => v is num && v > 0 ? v.toDouble() : null;
  static String? _text(Object? v) => v is String && v.isNotEmpty ? v : null;
}
