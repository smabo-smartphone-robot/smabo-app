/// The shape of an arm (the `arms` of `/joint_info`): from the joints' positions to
/// where the tip is, and back.
///
/// The device that drives the arm tells its shape, so the tools that move the
/// tip work with any arm. For smabo's own arm on the ESP32, whose firmware does
/// not tell it, [ArmShape.smabo] is used.
///
/// Frame: the robot's `base_link`; x forward, y left, z up, in m. Only the
/// tip's position is worked out, not which way it points.
library;

import 'dart:math' as math;

import 'joints.dart';

typedef Vec = (double, double, double);

Vec _add(Vec a, Vec b) => (a.$1 + b.$1, a.$2 + b.$2, a.$3 + b.$3);
Vec _sub(Vec a, Vec b) => (a.$1 - b.$1, a.$2 - b.$2, a.$3 - b.$3);
Vec _scale(Vec a, double k) => (a.$1 * k, a.$2 * k, a.$3 * k);
double _length(Vec a) => math.sqrt(a.$1 * a.$1 + a.$2 * a.$2 + a.$3 * a.$3);

double _dot(Vec a, Vec b) => a.$1 * b.$1 + a.$2 * b.$2 + a.$3 * b.$3;
Vec _cross(Vec a, Vec b) => (a.$2 * b.$3 - a.$3 * b.$2, a.$3 * b.$1 - a.$1 * b.$3, a.$1 * b.$2 - a.$2 * b.$1);

/// A rotation, as its three columns.
class _Rot {
  const _Rot(this.x, this.y, this.z);
  static const none = _Rot((1, 0, 0), (0, 1, 0), (0, 0, 1));
  final Vec x, y, z;

  Vec apply(Vec v) => _add(_add(_scale(x, v.$1), _scale(y, v.$2)), _scale(z, v.$3));
  _Rot then(_Rot o) => _Rot(apply(o.x), apply(o.y), apply(o.z));

  /// As in a URDF: about the fixed x, then y, then z.
  factory _Rot.rpy(Vec r) => _Rot.about((0, 0, 1), r.$3).then(_Rot.about((0, 1, 0), r.$2)).then(_Rot.about((1, 0, 0), r.$1));

  factory _Rot.about(Vec axis, double angle) {
    final c = math.cos(angle), s = math.sin(angle);
    Vec turn(Vec v) => _add(_add(_scale(v, c), _scale(_cross(axis, v), s)), _scale(axis, _dot(axis, v) * (1 - c)));
    return _Rot(turn((1, 0, 0)), turn((0, 1, 0)), turn((0, 0, 1)));
  }
}

/// One step from the robot to the tip, as a URDF joint: go by [xyz], turn by
/// [rpy], then turn about (or slide along) [axis] by the position of [joint]
/// (null: fixed).
class ArmStep {
  ArmStep(this.xyz, {this.rpy = (0, 0, 0), this.joint, this.axis = (0, 0, 1)}) : _turn = _Rot.rpy(rpy);
  final Vec xyz, rpy, axis;
  final String? joint;
  final _Rot _turn;
}

/// A box no part of the arm may enter (the robot's own body).
class KeepOut {
  const KeepOut(this.min, this.max);
  final Vec min, max;

  bool has(Vec p) =>
      p.$1 > min.$1 && p.$1 < max.$1 && p.$2 > min.$2 && p.$2 < max.$2 && p.$3 > min.$3 && p.$3 < max.$3;
}

/// The joint that opens and closes the gripper, and where it is open and closed.
class Gripper {
  const Gripper(this.joint, {required this.open, required this.closed});
  final String joint;
  final double open, closed;
}

class ArmShape {
  ArmShape(this.name, this.steps, {this.gripper, this.keepOut = const []});
  final String name;
  final List<ArmStep> steps;
  final Gripper? gripper;
  final List<KeepOut> keepOut;

  late final List<String> joints = [for (final s in steps) if (s.joint != null) s.joint!];

  /// smabo's arm: the numbers of smabo_description/urdf/smabo_arm.xacro. The box
  /// is smabo's body with the phone in front, 5 mm wider.
  static final smabo = ArmShape(
    'arm',
    [
      ArmStep((0.010, 0, 0.105), joint: 'arm_joint_1'),
      ArmStep((0, 0, 0.0365), joint: 'arm_joint_2', axis: (0, 1, 0)),
      ArmStep((0, 0, 0.0515), joint: 'arm_joint_3', axis: (0, 1, 0)),
      ArmStep((0.0125, 0.0012, 0.06745)),
    ],
    gripper: const Gripper('arm_joint_4', open: math.pi / 2, closed: -math.pi / 2),
    keepOut: const [KeepOut((-0.06, -0.08, 0), (0.067, 0.08, 0.095))],
  );

  /// Where each step ends, the tip last.
  List<Vec> points(Map<String, double> at, Set<String> sliding) {
    Vec p = (0, 0, 0);
    var r = _Rot.none;
    final out = <Vec>[];
    for (final s in steps) {
      p = _add(p, r.apply(s.xyz));
      r = r.then(s._turn);
      final q = s.joint == null ? null : at[s.joint];
      if (q != null) {
        sliding.contains(s.joint) ? p = _add(p, r.apply(_scale(s.axis, q))) : r = r.then(_Rot.about(s.axis, q));
      }
      out.add(p);
    }
    return out;
  }

  /// Whether a part of the arm is inside the robot's own body.
  bool hits(List<Vec> points) {
    if (keepOut.isEmpty) return false;
    for (var i = 1; i < points.length; i++) {
      for (var k = 1; k <= 8; k++) {
        final p = _add(points[i - 1], _scale(_sub(points[i], points[i - 1]), k / 8));
        if (keepOut.any((b) => b.has(p))) return true;
      }
    }
    return false;
  }

  Map<String, dynamic> toJson() => {
        'name': name,
        'steps': [
          for (final s in steps)
            {
              'xyz': _list(s.xyz),
              if (s.rpy != (0.0, 0.0, 0.0)) 'rpy': _list(s.rpy),
              if (s.joint != null) ...{'joint': s.joint, 'axis': _list(s.axis)},
            }
        ],
        if (gripper case final g?) ...{'gripper_joint': g.joint, 'gripper_open': g.open, 'gripper_closed': g.closed},
        if (keepOut.isNotEmpty) 'keep_out': [for (final b in keepOut) {'min': _list(b.min), 'max': _list(b.max)}],
      };

  /// One entry of a device's `arms`; null when the tip cannot be worked out from it.
  static ArmShape? parse(Object? raw) {
    if (raw is! Map || raw['name'] is! String || raw['steps'] is! List) return null;
    final steps = <ArmStep>[];
    for (final s in raw['steps'] as List) {
      if (s is! Map) return null;
      final xyz = _vec(s['xyz']), rpy = _vec(s['rpy'] ?? const [0, 0, 0]);
      var axis = _vec(s['axis'] ?? const [0, 0, 0]);
      final joint = s['joint'] ?? '';
      if (xyz == null || rpy == null || axis == null || joint is! String) return null;
      if (_length(axis) < 1e-6) axis = (0.0, 0.0, 1.0); // not told
      final size = _length(axis);
      steps.add(ArmStep(xyz, rpy: rpy, joint: joint.isEmpty ? null : joint, axis: _scale(axis, 1 / size)));
    }
    final g = raw['gripper_joint'], open = raw['gripper_open'] ?? 0, closed = raw['gripper_closed'] ?? 0;
    final boxes = raw['keep_out'];
    final keepOut = <KeepOut>[];
    if (boxes is List) {
      for (final b in boxes) {
        final lo = b is Map ? _vec(b['min']) : null, hi = b is Map ? _vec(b['max']) : null;
        if (lo == null || hi == null) return null; // not safe to go without it
        keepOut.add(KeepOut(lo, hi));
      }
    }
    final shape = ArmShape(raw['name'] as String, steps,
        gripper: g is String && g.isNotEmpty && open is num && closed is num
            ? Gripper(g, open: open.toDouble(), closed: closed.toDouble())
            : null,
        keepOut: keepOut);
    return shape.joints.isEmpty || shape.joints.toSet().length != shape.joints.length ? null : shape;
  }

  static List<double> _list(Vec v) => [v.$1, v.$2, v.$3];

  static Vec? _vec(Object? v) => v is List && v.length == 3 && v.every((e) => e is num && e.isFinite)
      ? ((v[0] as num).toDouble(), (v[1] as num).toDouble(), (v[2] as num).toDouble())
      : null;
}

/// How to bring the tip somewhere: the joints' positions one after another
/// ([path]), or why not ([nearest]: the closest the tip can get; [hitsBody]).
class ArmPlan {
  ArmPlan.go(this.path, this.straight) : nearest = null, hitsBody = false;
  ArmPlan.tooFar(Vec this.nearest) : path = const [], straight = false, hitsBody = false;
  ArmPlan.blocked() : path = const [], straight = false, nearest = null, hitsBody = true;
  final List<Map<String, double>> path;

  /// The tip goes along a straight line.
  final bool straight;
  final Vec? nearest;
  final bool hitsBody;
}

/// An arm with its joints (their ranges and kinds).
class ArmSolver {
  ArmSolver(this.shape, Map<String, Joint> joints)
      : _joints = [for (final n in shape.joints) joints[n]!],
        _sliding = {for (final n in shape.joints) if (!joints[n]!.revolute) n};

  final ArmShape shape;
  final List<Joint> _joints;
  final Set<String> _sliding;

  static const _exact = 0.001; // m: there
  static const _near = 0.01; // m: near enough to go, and tell how far it got
  static const _stride = 0.005; // m between the points of a straight line
  static const _jump = 0.35; // rad: more than this in one stride is another way to hold the arm

  Map<String, double> _named(List<double> q) => {for (var i = 0; i < q.length; i++) _joints[i].name: q[i]};
  List<double> _order(Map<String, double> at) =>
      [for (final j in _joints) at[j.name]!.clamp(j.min, j.max).toDouble()];
  Vec _tip(List<double> q) => shape.points(_named(q), _sliding).last;

  Vec tip(Map<String, double> at) => shape.points(at, _sliding).last;

  /// From the joints at [from], the tip to [target].
  ArmPlan plan(Map<String, double> from, Vec target) {
    final start = _order(from);
    final origin = _tip(start);
    var (goal, off) = _solve(start, target);
    // Another way to hold the arm may reach it: the one nearest to now.
    if (off > _exact) {
      final rnd = math.Random(1);
      var turn = double.infinity;
      for (var i = 0; i < 24; i++) {
        final (q, o) = _solve([for (final j in _joints) j.min + rnd.nextDouble() * (j.max - j.min)], target);
        final t = _most(start, q);
        if (o <= _exact ? off > _exact || t < turn : o < off - 1e-4) (goal, off, turn) = (q, o, t);
      }
    }
    if (off > _near) return ArmPlan.tooFar(_tip(goal));

    final end = _tip(goal);
    final line = _line(start, origin, end);
    if (line != null && !_hits(start, line)) return ArmPlan.go([for (final q in line) _named(q)], true);
    final n = math.max(1, (_most(start, goal) / 0.05).ceil());
    final swing = [
      for (var k = 1; k <= n; k++) [for (var i = 0; i < goal.length; i++) start[i] + (goal[i] - start[i]) * k / n]
    ];
    if (_hits(start, swing)) return ArmPlan.blocked();
    return ArmPlan.go([for (final q in swing) _named(q)], false);
  }

  List<List<double>>? _line(List<double> start, Vec from, Vec to) {
    final n = math.max(1, (_length(_sub(to, from)) / _stride).ceil());
    final out = <List<double>>[];
    var q = start;
    for (var k = 1; k <= n; k++) {
      final (next, off) = _solve(q, _add(from, _scale(_sub(to, from), k / n)));
      if (off > _exact * 2 || _most(q, next) > _jump) return null;
      out.add(q = next);
    }
    return out;
  }

  /// Goes into the robot's body; an arm that is in it already may come out.
  bool _hits(List<double> start, List<List<double>> path) {
    final hit = [for (final q in [start, ...path]) shape.hits(shape.points(_named(q), _sliding))];
    return hit.last || hit.skipWhile((h) => h).any((h) => h);
  }

  /// The largest change of a joint (a sliding one counts 1 cm as 0.1 rad).
  double _most(List<double> a, List<double> b) {
    var most = 0.0;
    for (var i = 0; i < a.length; i++) {
      most = math.max(most, (a[i] - b[i]).abs() * (_joints[i].revolute ? 1 : 10));
    }
    return most;
  }

  /// Damped least squares from [seed], within the joints' ranges; with how far
  /// off the tip still is.
  (List<double>, double) _solve(List<double> seed, Vec target) {
    var q = List.of(seed);
    var best = q;
    var bestOff = double.infinity;
    var since = 0;
    for (var round = 0; round < 150; round++) {
      final at = _tip(q);
      var e = _sub(target, at);
      final off = _length(e);
      if (off < bestOff - 1e-6) {
        (best, bestOff, since) = (q, off, 0);
      } else if (++since > 15) {
        break;
      }
      if (off < _exact / 10) break;
      if (off > 0.02) e = _scale(e, 0.02 / off);
      const h = 1e-5, damping = 1e-5;
      final columns = [
        for (var i = 0; i < q.length; i++)
          _scale(_sub(_tip([for (var k = 0; k < q.length; k++) q[k] + (k == i ? h : 0)]), at), 1 / h)
      ];
      // (J Jᵀ + damping) y = e, then Jᵀ y
      double row(double Function(Vec) a, double Function(Vec) b) =>
          columns.fold(0.0, (s, c) => s + a(c) * b(c));
      double x(Vec v) => v.$1;
      double y(Vec v) => v.$2;
      double z(Vec v) => v.$3;
      final xx = row(x, x), yy = row(y, y), zz = row(z, z), xy = row(x, y), xz = row(x, z), yz = row(y, z);
      final Vec c1 = (xx + damping, xy, xz), c2 = (xy, yy + damping, yz), c3 = (xz, yz, zz + damping);
      final det = _dot(c1, _cross(c2, c3));
      if (det.abs() < 1e-30) break;
      final Vec s = (
        _dot(e, _cross(c2, c3)) / det,
        _dot(c1, _cross(e, c3)) / det,
        _dot(c1, _cross(c2, e)) / det,
      );
      q = [
        for (var i = 0; i < q.length; i++)
          (q[i] + _dot(columns[i], s).clamp(-0.3, 0.3)).clamp(_joints[i].min, _joints[i].max).toDouble()
      ];
    }
    return (best, bestOff);
  }
}
