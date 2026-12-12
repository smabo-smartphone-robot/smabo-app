/// Image-processing settings and policy for smabo — pure Dart, no OpenCV.
///
/// A port of the earlier Python server's `vision.py` (the non-CV half): the
/// `/vision/config` settings, the Detection2DArray builder, and the policies
/// that turn one detection into `/look_at`, `/servo/command` and `/cmd_vel`.
/// The numbers and message shapes are the same as there, so smabo-web
/// works unchanged. The detectors themselves are in `detectors.dart`.
library;

import 'dart:math' as math;

const visionModes = ['off', 'aruco', 'color', 'face', 'qr'];

/// Named colour presets as OpenCV HSV ranges (H 0–179, S/V 0–255).
const colorHsv = <String, List<(List<int>, List<int>)>>{
  'red': [([0, 110, 90], [10, 255, 255]), ([170, 110, 90], [179, 255, 255])],
  'orange': [([11, 120, 110], [22, 255, 255])],
  'yellow': [([23, 90, 110], [35, 255, 255])],
  'green': [([36, 80, 70], [85, 255, 255])],
  'cyan': [([86, 80, 70], [100, 255, 255])],
  'blue': [([101, 90, 70], [130, 255, 255])],
  'purple': [([131, 70, 70], [160, 255, 255])],
};

const defaultArucoDict = 'DICT_4X4_50';
const defaultHfovDeg = 60.0;

/// `"#RRGGBB"` / `"RRGGBB"` / `[r, g, b]` → `[r, g, b]` (0–255), else null.
List<int>? parseRgb(Object? v) {
  if (v == null || v == '') return null;
  if (v is String) {
    final s = v.startsWith('#') ? v.substring(1) : v;
    if (s.length != 6) return null;
    final out = <int>[];
    for (var i = 0; i < 6; i += 2) {
      final n = int.tryParse(s.substring(i, i + 2), radix: 16);
      if (n == null) return null;
      out.add(n);
    }
    return out;
  }
  if (v is List && v.length == 3) {
    final out = <int>[];
    for (final c in v) {
      if (c is! num) return null;
      out.add(c.toInt().clamp(0, 255));
    }
    return out;
  }
  return null;
}

String rgbToHex(List<int> rgb) =>
    '#${rgb.map((c) => c.clamp(0, 255).toRadixString(16).padLeft(2, '0')).join()}';

double _d(Object? v, double def) => v is num ? v.toDouble() : (v is String ? double.tryParse(v) ?? def : def);
int _i(Object? v, int def) => v is num ? v.toInt() : (v is String ? int.tryParse(v) ?? def : def);
bool _b(Object? v, bool def) => v is bool ? v : def;
Map<String, dynamic> _m(Object? v) => v is Map ? Map<String, dynamic>.from(v) : const {};

/// Resolved settings from the `/vision/config` message (the keys smabo-web sends).
class VisionConfig {
  VisionConfig([Map<String, dynamic>? raw]) {
    raw ??= const {};
    enabled = _b(raw['enabled'], false);
    final m = raw['mode'];
    mode = visionModes.contains(m) ? m as String : 'off';
    color = raw['color'] is String ? raw['color'] as String : 'red';
    colorRgb = parseRgb(raw['color_rgb']);
    colorHueTol = _i(raw['color_hue_tol'], 12);
    colorSMin = _i(raw['color_s_min'], 70);
    colorVMin = _i(raw['color_v_min'], 60);
    minAreaFrac = _d(raw['min_area_frac'], 0.0008);
    captureFps = _d(raw['capture_fps'], 30.0).clamp(1.0, 30.0);
    speak = _b(raw['speak'], false);
    arucoDict = raw['aruco_dict'] is String ? raw['aruco_dict'] as String : defaultArucoDict;
    final tm = raw['target_marker_id'];
    targetMarkerId = (tm == null || tm == '') ? null : '$tm';
    hfovDeg = _d(raw['hfov_deg'], defaultHfovDeg);
    final tj = _m(raw['target_joints']);
    panJoint = tj['pan'] is String ? tj['pan'] as String : 'head_pan';
    // Tilt is not a default joint; only driven when configured explicitly.
    tiltJoint = tj['tilt'] is String ? tj['tilt'] as String : '';
    panSign = _d(tj['pan_sign'], 1.0);
    tiltSign = _d(tj['tilt_sign'], 1.0);
    servoKp = _d(tj['kp'] ?? tj['gain'], 0.5);
    servoKi = _d(tj['ki'], 0.0);
    servoKd = _d(tj['kd'], 0.03);
    servoLostTolerance = _i(tj['lost_tolerance'], 0);
    final bh = _m(raw['behaviors']);
    doLookAt = _b(bh['look_at'], true);
    doServo = _b(bh['servo'], false);
    doDrive = _b(bh['drive'], false);
    final dr = _m(raw['drive']);
    driveTargetFrac = _d(dr['target_area_frac'], 0.10);
    driveKpAng = _d(dr['kp_ang'] ?? dr['k_ang'], 1.5);
    driveKiAng = _d(dr['ki_ang'], 0.0);
    driveKdAng = _d(dr['kd_ang'], 0.15);
    driveKpLin = _d(dr['kp_lin'] ?? dr['k_lin'], 2.0);
    driveKiLin = _d(dr['ki_lin'], 0.0);
    driveKdLin = _d(dr['kd_lin'], 0.0);
    driveMaxAng = _d(dr['max_ang'], 1.0);
    driveMaxLin = _d(dr['max_lin'], 0.20);
    driveDeadzone = _d(dr['deadzone'], 0.02);
    driveLostTolerance = _i(dr['lost_tolerance'], 0);
  }

  late bool enabled;
  late String mode;
  late String color;
  late List<int>? colorRgb;
  late int colorHueTol, colorSMin, colorVMin;
  late double minAreaFrac, captureFps;
  late bool speak;
  late String arucoDict;
  late String? targetMarkerId;
  late double hfovDeg;
  late String panJoint, tiltJoint;
  late double panSign, tiltSign, servoKp, servoKi, servoKd;
  late int servoLostTolerance;
  late bool doLookAt, doServo, doDrive;
  late double driveTargetFrac, driveKpAng, driveKiAng, driveKdAng;
  late double driveKpLin, driveKiLin, driveKdLin, driveMaxAng, driveMaxLin, driveDeadzone;
  late int driveLostTolerance;

  bool get active => enabled && mode != 'off';

  Map<String, dynamic> toJson() => {
        'enabled': enabled, 'mode': mode, 'color': color,
        'color_rgb': colorRgb, 'color_hue_tol': colorHueTol,
        'color_s_min': colorSMin, 'color_v_min': colorVMin,
        'min_area_frac': minAreaFrac, 'capture_fps': captureFps,
        'speak': speak, 'aruco_dict': arucoDict,
        'target_marker_id': targetMarkerId, 'hfov_deg': hfovDeg,
        'target_joints': {
          'pan': panJoint, 'tilt': tiltJoint, 'pan_sign': panSign, 'tilt_sign': tiltSign,
          'kp': servoKp, 'ki': servoKi, 'kd': servoKd, 'lost_tolerance': servoLostTolerance,
        },
        'behaviors': {'look_at': doLookAt, 'servo': doServo, 'drive': doDrive},
        'drive': {
          'target_area_frac': driveTargetFrac,
          'kp_ang': driveKpAng, 'ki_ang': driveKiAng, 'kd_ang': driveKdAng,
          'kp_lin': driveKpLin, 'ki_lin': driveKiLin, 'kd_lin': driveKdLin,
          'max_ang': driveMaxAng, 'max_lin': driveMaxLin,
          'deadzone': driveDeadzone, 'lost_tolerance': driveLostTolerance,
        },
      };
}

/// Deep-merge a partial `/vision/config` onto [base] (nested maps merge per key).
Map<String, dynamic> mergeConfig(Map<String, dynamic> base, Map<String, dynamic> patch) {
  final out = {for (final e in base.entries) e.key: e.value is Map ? Map<String, dynamic>.from(e.value as Map) : e.value};
  for (final e in patch.entries) {
    final cur = out[e.key];
    if (e.value is Map && cur is Map) {
      out[e.key] = {...cur, ...Map<String, dynamic>.from(e.value as Map)};
    } else {
      out[e.key] = e.value;
    }
  }
  return out;
}

/// One detection in pixel coordinates (bbox centre and size).
class Detection {
  const Detection(this.classId, this.score, this.cx, this.cy, this.w, this.h);
  final String classId;
  final double score, cx, cy, w, h;

  Detection scaled(double k) => Detection(classId, score, cx * k, cy * k, w * k, h * k);

  List<Object> toList() => [classId, score, cx, cy, w, h];
  static Detection fromList(List l) => Detection(l[0] as String, (l[1] as num).toDouble(),
      (l[2] as num).toDouble(), (l[3] as num).toDouble(), (l[4] as num).toDouble(), (l[5] as num).toDouble());
}

/// Drop near-coincident detections (the same marker found by several dicts);
/// keeps the larger one when centres are within half the smaller width.
List<Detection> dedupDetections(List<Detection> dets) {
  final sorted = [...dets]..sort((a, b) => (b.w * b.h).compareTo(a.w * a.h));
  final kept = <Detection>[];
  for (final d in sorted) {
    final dup = kept.any((k) =>
        math.sqrt(math.pow(d.cx - k.cx, 2) + math.pow(d.cy - k.cy, 2)) < 0.5 * math.min(d.w, k.w));
    if (!dup) kept.add(d);
  }
  return kept;
}

/// Minimum-size filter: the shorter bbox side must be ≥ sqrt(minAreaFrac·W·H)
/// (the reference square smabo-web shows). Strings of dropped detections go too.
(List<Detection>, List<String>) filterMinSize(
    List<Detection> d, List<String> s, double minAreaFrac, int w, int h) {
  if (minAreaFrac <= 0 || d.isEmpty) return (d, s);
  final minDim = math.sqrt(minAreaFrac * w * h);
  final kept = d.where((x) => math.min(x.w, x.h) >= minDim).toList();
  if (s.isEmpty) return (kept, s);
  final survivors = kept.map((x) => x.classId).toSet();
  return (kept, s.where(survivors.contains).toList());
}

/// `vision_msgs/Detection2DArray`-shaped map (plus smabo's source image size hint).
Map<String, dynamic> toDetection2DArray(
    List<Detection> dets, String frameId, Map<String, dynamic> stamp, int imgW, int imgH) {
  final header = {'stamp': stamp, 'frame_id': frameId};
  return {
    'header': header,
    'detections': [
      for (final d in dets)
        {
          'header': header,
          'bbox': {
            'center': {'position': {'x': d.cx, 'y': d.cy}, 'theta': 0.0},
            'size_x': d.w,
            'size_y': d.h,
          },
          'results': [
            {'hypothesis': {'class_id': d.classId, 'score': d.score}}
          ],
        }
    ],
    'source_img_width': imgW,
    'source_img_height': imgH,
  };
}

/// Single-axis PID state; [reset] when the target is lost.
class PidState {
  double integral = 0;
  double? prevError, prevT;

  void reset() {
    integral = 0;
    prevError = null;
    prevT = null;
  }

  /// [t] in seconds (monotonic).
  double compute(double error, double kp, double ki, double kd, double t) {
    final dt = prevT != null ? t - prevT! : 0.0;
    if (dt > 0 && dt < 1) integral += error * dt;
    final deriv = (prevError != null && dt > 0) ? (error - prevError!) / dt : 0.0;
    prevError = error;
    prevT = t;
    return kp * error + ki * integral + kd * deriv;
  }
}

/// The detection to act on: the preferred id if present, else the largest.
Detection? pickTarget(List<Detection> dets, String? targetId) {
  if (dets.isEmpty) return null;
  if (targetId != null) {
    for (final d in dets) {
      if (d.classId == targetId) return d;
    }
  }
  return dets.reduce((a, b) => b.w * b.h > a.w * a.h ? b : a);
}

/// Pixel position → direction in the robot frame (REP-103: forward, left, up).
(double, double, double) bboxToDirection(double cx, double cy, num w, num h, double hfovDeg) {
  if (w <= 0 || h <= 0) return (1.0, 0.0, 0.0);
  final un = (cx - w / 2) / (w / 2);
  final vn = (cy - h / 2) / (h / 2);
  final hfov = hfovDeg * math.pi / 180;
  final vfov = 2 * math.atan(math.tan(hfov / 2) * (h / w));
  final az = un * (hfov / 2);
  final el = -vn * (vfov / 2);
  return (math.cos(el) * math.cos(az), math.cos(el) * math.sin(az), math.sin(el));
}

/// `geometry_msgs/PoseStamped` whose position is the look-at direction.
Map<String, dynamic> directionToLookAt((double, double, double) dir, String frameId, Map<String, dynamic> stamp) => {
      'header': {'stamp': stamp, 'frame_id': frameId},
      'pose': {
        'position': {'x': dir.$1, 'y': dir.$2, 'z': dir.$3},
        'orientation': {'x': 0.0, 'y': 0.0, 'z': 0.0, 'w': 1.0},
      },
    };

/// `trajectory_msgs/JointTrajectory` aiming the neck at [dir] (PID on the angle
/// error, added to the current joint angle). Null when no joint can be driven.
Map<String, dynamic>? directionToServo(
  (double, double, double) dir,
  VisionConfig cfg,
  Map<String, dynamic> stamp, {
  Set<String>? jointsAvailable,
  Map<String, double> jointAngles = const {},
  PidState? panPid,
  PidState? tiltPid,
  required double t,
}) {
  final (x, y, z) = dir;
  final panErr = cfg.panSign * math.atan2(y, x);
  final tiltErr = cfg.tiltSign * math.atan2(z, math.sqrt(x * x + y * y));
  final names = <String>[];
  final positions = <double>[];
  for (final (joint, err, pid) in [(cfg.panJoint, panErr, panPid), (cfg.tiltJoint, tiltErr, tiltPid)]) {
    if (joint.isEmpty) continue;
    if (jointsAvailable != null && !jointsAvailable.contains(joint)) continue;
    final out = pid != null ? pid.compute(err, cfg.servoKp, cfg.servoKi, cfg.servoKd, t) : cfg.servoKp * err;
    names.add(joint);
    positions.add((jointAngles[joint] ?? 0.0) + out);
  }
  if (names.isEmpty) return null;
  return {
    'header': {'stamp': stamp, 'frame_id': ''},
    'joint_names': names,
    'points': [
      {'positions': positions, 'velocities': <double>[], 'time_from_start': {'sec': 0, 'nanosec': 0}}
    ],
  };
}

Map<String, dynamic> stopTwist() => {
      'linear': {'x': 0.0, 'y': 0.0, 'z': 0.0},
      'angular': {'x': 0.0, 'y': 0.0, 'z': 0.0},
    };

/// Follow [target] with the mobile base → `geometry_msgs/Twist`. Turns to keep
/// it centred and approaches / backs off to hold its apparent size (using
/// sqrt(area) ∝ 1/distance so near and far errors are symmetric). Stops when
/// there is no target.
Map<String, dynamic> toCmdVel(Detection? target, int w, int h, VisionConfig cfg,
    {PidState? angPid, PidState? linPid, required double t}) {
  if (target == null || w <= 0 || h <= 0) return stopTwist();
  final un = (target.cx - w / 2) / (w / 2);
  final areaFrac = target.w * target.h / (w * h);
  final angErr = -un;
  final angRaw = angPid != null
      ? angPid.compute(angErr, cfg.driveKpAng, cfg.driveKiAng, cfg.driveKdAng, t)
      : cfg.driveKpAng * angErr;
  final ang = angRaw.clamp(-cfg.driveMaxAng, cfg.driveMaxAng);
  final linErr = math.sqrt(math.max(cfg.driveTargetFrac, 0)) - math.sqrt(math.max(areaFrac, 0));
  double lin;
  if (linErr.abs() < cfg.driveDeadzone) {
    lin = 0;
    linPid?.integral = 0;
  } else {
    var linRaw = linPid != null
        ? linPid.compute(linErr, cfg.driveKpLin, cfg.driveKiLin, cfg.driveKdLin, t)
        : cfg.driveKpLin * linErr;
    if (un.abs() > 0.5) linRaw = math.min(linRaw, 0); // face the target before approaching
    lin = linRaw.clamp(-cfg.driveMaxLin, cfg.driveMaxLin);
  }
  return {
    'linear': {'x': lin, 'y': 0.0, 'z': 0.0},
    'angular': {'x': 0.0, 'y': 0.0, 'z': ang},
  };
}

/// HSV ranges around a target RGB (hue window ±[hueTol], split at the 0/179 wrap).
/// [hue] is the OpenCV hue (0–179) of the RGB, computed by the caller.
List<(List<int>, List<int>)> hsvRangesAround(int hue, int hueTol, int sMin, int vMin) {
  final lo = hue - hueTol, hi = hue + hueTol;
  if (lo < 0) {
    return [([0, sMin, vMin], [hi, 255, 255]), ([180 + lo, sMin, vMin], [179, 255, 255])];
  }
  if (hi > 179) {
    return [([lo, sMin, vMin], [179, 255, 255]), ([0, sMin, vMin], [hi - 180, 255, 255])];
  }
  return [([lo, sMin, vMin], [hi, 255, 255])];
}
