/// Differential-drive odometry (port of the earlier Python server's odometry.py).
///
/// Pure: [Odometry.integrate] returns plain values; frames.dart turns them
/// into a rosbridge `/odom` frame. Wheel geometry, covariance and frame names
/// come from the robot's base ([Odometry.base], base.dart).
library;

import 'dart:math' as math;

import 'base.dart';

const _big = 1e6; // variance for unmeasured DoF (z, roll, pitch)

double _num(Map cfg, String key, double fallback) {
  final v = cfg[key];
  return v is num ? v.toDouble() : fallback;
}

/// The 36-element (6x6 row-major) pose covariance for nav_msgs/Odometry.
List<double> buildPoseCovariance(Map cov) {
  final c = List<double>.filled(36, 0.0);
  c[0] = _num(cov, 'pose_xx', 0.001);
  c[7] = _num(cov, 'pose_yy', 0.001);
  c[14] = _big;
  c[21] = _big;
  c[28] = _big;
  c[35] = _num(cov, 'pose_aa', 0.001);
  return c;
}

/// The 36-element (6x6 row-major) twist covariance for nav_msgs/Odometry.
List<double> buildTwistCovariance(Map cov) {
  final c = List<double>.filled(36, 0.0);
  c[0] = _num(cov, 'twist_vv', 0.001);
  c[7] = _big;
  c[14] = _big;
  c[21] = _big;
  c[28] = _big;
  c[35] = _num(cov, 'twist_ww', 0.001);
  return c;
}

class OdomResult {
  OdomResult(this.x, this.y, this.theta, this.vx, this.wz, this.cov, this.odomFrame, this.baseFrame);
  final double x, y, theta, vx, wz;
  final Map cov;
  final String odomFrame, baseFrame;
}

class Odometry {
  double x = 0, y = 0, theta = 0;
  Base base = const Base();

  /// Integrate one wheel-velocity sample (m/s, s); null if [dt] <= 0.
  OdomResult? integrate(double vLeft, double vRight, double dt) {
    if (dt <= 0) return null;
    final sep = base.wheelSeparation ?? 0.13;
    final dL = vLeft * dt, dR = vRight * dt;
    final dCenter = (dL + dR) / 2.0;
    final dTheta = (dR - dL) / sep;
    x += dCenter * math.cos(theta + dTheta / 2.0);
    y += dCenter * math.sin(theta + dTheta / 2.0);
    theta += dTheta;
    theta = math.atan2(math.sin(theta), math.cos(theta));
    return OdomResult(
      x, y, theta, dCenter / dt, dTheta / dt,
      base.covariance,
      base.odomFrame ?? 'odom',
      base.baseFrame ?? 'base_link',
    );
  }
}
