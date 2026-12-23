/// The shape of an arm (the `arms` of `/joint_info`): from the joints' positions to
/// where the tip is, and back.
///
/// The device that drives the arm tells its shape, so the tools that move the
/// tip work with any arm.
///
/// Frame: the robot's `base_link`; x forward, y left, z up, in m. The tip's
/// position is worked out, and with enough joints also which way it points
/// ([ArmShape.approach]) and how far it is twisted about that.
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
  Vec back(Vec v) => (_dot(x, v), _dot(y, v), _dot(z, v));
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

/// Where the tip is, which way it points and a direction square to that
/// (both of length 1); all in `base_link`.
class TipPose {
  const TipPose(this.at, this.point, this.side);
  final Vec at, point, side;
}

class ArmShape {
  ArmShape(this.name, this.steps, {this.gripper, this.keepOut = const [], this.approach});
  final String name;
  final List<ArmStep> steps;
  final Gripper? gripper;
  final List<KeepOut> keepOut;

  /// Which way the fingers reach, in the frame of the tip; null: not told, the
  /// way the last step goes is used.
  final Vec? approach;

  late final List<String> joints = [for (final s in steps) if (s.joint != null) s.joint!];

  /// The way the tip points, in its own frame, and one square to it.
  late final (Vec, Vec) _tipAxes = () {
    var a = approach;
    if (a == null && steps.isNotEmpty && _length(steps.last.xyz) > 1e-6) {
      a = steps.last._turn.back(_scale(steps.last.xyz, 1 / _length(steps.last.xyz)));
    }
    a ??= (0.0, 0.0, 1.0);
    var side = _cross(a, (1.0, 0.0, 0.0));
    if (_length(side) < 0.3) side = _cross(a, (0.0, 1.0, 0.0));
    return (a, _scale(side, 1 / _length(side)));
  }();

  /// Where each step ends, the tip last.
  List<Vec> points(Map<String, double> at, Set<String> sliding) => _walk(at, sliding).$1;

  TipPose pose(Map<String, double> at, Set<String> sliding) {
    final (out, r) = _walk(at, sliding);
    return TipPose(out.last, r.apply(_tipAxes.$1), r.apply(_tipAxes.$2));
  }

  (List<Vec>, _Rot) _walk(Map<String, double> at, Set<String> sliding) {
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
    return (out, r);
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
        if (approach case final a?) 'approach': _list(a),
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
    var approach = raw['approach'] == null ? null : _vec(raw['approach']);
    if (raw['approach'] != null && approach == null) return null;
    if (approach != null && _length(approach) < 1e-6) approach = null; // all 0: not told (as a ROS message sends it)
    if (approach != null) approach = _scale(approach, 1 / _length(approach));
    final shape = ArmShape(raw['name'] as String, steps,
        gripper: g is String && g.isNotEmpty && open is num && closed is num
            ? Gripper(g, open: open.toDouble(), closed: closed.toDouble())
            : null,
        keepOut: keepOut,
        approach: approach);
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
  ArmPlan.go(this.path, this.straight) : nearest = null, hitsBody = false, cannotPoint = false, pointOffDeg = null;
  ArmPlan.tooFar(Vec this.nearest)
      : path = const [], straight = false, hitsBody = false, cannotPoint = false, pointOffDeg = null;
  ArmPlan.blocked() : path = const [], straight = false, nearest = null, hitsBody = true, cannotPoint = false, pointOffDeg = null;
  ArmPlan.pointless(this.pointOffDeg)
      : path = const [], straight = false, nearest = null, hitsBody = false, cannotPoint = true;
  final List<Map<String, double>> path;

  /// The tip goes along a straight line.
  final bool straight;
  final Vec? nearest;
  final bool hitsBody;

  /// The tip can get there, but not pointing that way.
  final bool cannotPoint;

  /// With [cannotPoint]: how far off the way it can get there points (deg);
  /// null when the place itself is out of reach pointing that way.
  final double? pointOffDeg;
}

/// The ways a tip can be told to point, in `base_link`.
const pointings = <String, Vec>{
  'down': (0, 0, -1),
  'forward': (1, 0, 0),
  'left': (0, 1, 0),
  'right': (0, -1, 0),
  'up': (0, 0, 1),
};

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

  TipPose pose(Map<String, double> at) => shape.pose(at, _sliding);
  TipPose _pose(List<double> q) => shape.pose(_named(q), _sliding);

  /// How many joints move the tip (the gripper is not one of them).
  int get joints => _joints.length;

  /// What the joints can choose besides where the tip is: nothing (3 or
  /// fewer), the way it points (4 or 5; at some places it cannot), or also the
  /// twist about that (6 or more).
  static bool canPoint(int joints) => joints >= 4;
  static bool canTwist(int joints) => joints >= 6;

  static const pointNear = 3.0; // deg: pointing that way

  /// From the joints at [from], the tip to [target], pointing [point] (unit;
  /// null: any way) and twisted [twist] (rad, from how it is now; null: any).
  ArmPlan planPose(Map<String, double> from, Vec target, {Vec? point, double? twist}) {
    if (point == null && twist == null) return plan(from, target);
    final start = _order(from);
    final now = _pose(start);
    final goalPoint = point ?? now.point;
    Vec? goalSide;
    if (twist != null) {
      // the side as it is, carried along to the new pointing, then twisted about it
      goalSide = _about(_carry(now.side, now.point, goalPoint), goalPoint, twist);
    }
    var (goal, off, turn) = _solvePose(start, target, goalPoint, goalSide);
    bool ok(double o, double t) => o <= _exact && t <= pointNear;
    if (!ok(off, turn)) {
      final rnd = math.Random(1);
      var move = double.infinity;
      for (var i = 0; i < 32; i++) {
        final (q, o, t) =
            _solvePose([for (final j in _joints) j.min + rnd.nextDouble() * (j.max - j.min)], target, goalPoint, goalSide);
        final m = _most(start, q);
        final better = ok(o, t) ? !ok(off, turn) || m < move : !ok(off, turn) && o + t / 300 < off + turn / 300 - 1e-6;
        if (better) (goal, off, turn, move) = (q, o, t, m);
      }
    }
    if (off > _near || turn > pointNear) {
      final where = plan(from, target);
      return where.nearest == null && !where.hitsBody ? ArmPlan.pointless(off <= _near ? turn : null) : where;
    }

    // along a straight line, turning on the way, when it can
    final n = math.max(math.max(1, (_length(_sub(target, now.at)) / _stride).ceil()),
        (_angle(now.point, goalPoint) / 0.05).ceil());
    List<List<double>>? line = [];
    var q = start;
    if (_dot(now.point, goalPoint) > -0.99) {
      for (var k = 1; k <= n; k++) {
        final f = k / n;
        final pt = _unit(_add(_scale(now.point, 1 - f), _scale(goalPoint, f)));
        final sd = goalSide == null ? null : _about(_carry(now.side, now.point, pt), pt, twist! * f);
        final (next, o, t) = _solvePose(q, _add(now.at, _scale(_sub(target, now.at), f)), pt, sd);
        if (o > _exact * 2 || t > pointNear * 2 || _most(q, next) > _jump) {
          line = null;
          break;
        }
        line!.add(q = next);
      }
    } else {
      line = null;
    }
    if (line != null && !_hits(start, line)) return ArmPlan.go([for (final q in line) _named(q)], true);
    final steps = math.max(1, (_most(start, goal) / 0.05).ceil());
    final swing = [
      for (var k = 1; k <= steps; k++) [for (var i = 0; i < goal.length; i++) start[i] + (goal[i] - start[i]) * k / steps]
    ];
    if (_hits(start, swing)) return ArmPlan.blocked();
    return ArmPlan.go([for (final q in swing) _named(q)], false);
  }

  static Vec _unit(Vec v) => _scale(v, 1 / _length(v));
  static double _angle(Vec a, Vec b) => math.acos(_dot(a, b).clamp(-1.0, 1.0));

  /// [v] turned about [axis] by [angle].
  static Vec _about(Vec v, Vec axis, double angle) => _Rot.about(axis, angle).apply(v);

  /// [v] turned the shortest way that brings [from] to [to].
  static Vec _carry(Vec v, Vec from, Vec to) {
    final axis = _cross(from, to);
    final s = _length(axis);
    if (s < 1e-9) return v; // the same way (or the very opposite: then any turn will do)
    return _about(v, _scale(axis, 1 / s), math.atan2(s, _dot(from, to)));
  }

  static const _turnWeight = 0.1; // m per rad: how much pointing counts against position

  /// Damped least squares for the tip at [target], pointing [point], with its
  /// side along [side] (null: any); with how far off the tip still is (m) and
  /// how far it points away (deg; the larger of the two ways).
  (List<double>, double, double) _solvePose(List<double> seed, Vec target, Vec point, Vec? side) {
    List<double> f(List<double> q) {
      final p = _pose(q);
      return [
        p.at.$1, p.at.$2, p.at.$3,
        _turnWeight * p.point.$1, _turnWeight * p.point.$2, _turnWeight * p.point.$3,
        if (side != null) ...[_turnWeight * p.side.$1, _turnWeight * p.side.$2, _turnWeight * p.side.$3],
      ];
    }

    final want = [
      target.$1, target.$2, target.$3,
      _turnWeight * point.$1, _turnWeight * point.$2, _turnWeight * point.$3,
      if (side != null) ...[_turnWeight * side.$1, _turnWeight * side.$2, _turnWeight * side.$3],
    ];
    (double, double) offs(List<double> q) {
      final p = _pose(q);
      final t = _angle(p.point, point);
      return (_length(_sub(target, p.at)), (side == null ? t : math.max(t, _angle(p.side, side))) * 180 / math.pi);
    }

    var q = List.of(seed);
    var best = q;
    var (bestOff, bestTurn) = offs(q);
    var since = 0;
    for (var round = 0; round < 200; round++) {
      final now = f(q);
      final e = [for (var i = 0; i < want.length; i++) want[i] - now[i]];
      final size = math.sqrt(e.fold(0.0, (a, v) => a + v * v));
      if (size > 0.02) {
        for (var i = 0; i < e.length; i++) {
          e[i] *= 0.02 / size;
        }
      }
      const h = 1e-5, damping = 1e-6;
      final cols = [
        for (var i = 0; i < q.length; i++)
          () {
            final g = f([for (var k = 0; k < q.length; k++) q[k] + (k == i ? h : 0)]);
            return [for (var r = 0; r < g.length; r++) (g[r] - now[r]) / h];
          }()
      ];
      // (Jᵀ J + damping) dq = Jᵀ e
      final n = q.length;
      final a = [
        for (var i = 0; i < n; i++)
          [
            for (var k = 0; k < n; k++)
              List.generate(e.length, (r) => cols[i][r] * cols[k][r]).fold(0.0, (s, v) => s + v) + (i == k ? damping : 0),
            List.generate(e.length, (r) => cols[i][r] * e[r]).fold(0.0, (s, v) => s + v),
          ]
      ];
      final dq = _gauss(a);
      if (dq == null) break;
      q = [for (var i = 0; i < n; i++) (q[i] + dq[i].clamp(-0.3, 0.3)).clamp(_joints[i].min, _joints[i].max).toDouble()];
      final (o, t) = offs(q);
      if (o + t / 300 < bestOff + bestTurn / 300 - 1e-7) {
        (best, bestOff, bestTurn, since) = (q, o, t, 0);
      } else if (++since > 20) {
        break;
      }
      if (o < _exact / 10 && t < 0.05) break;
    }
    return (best, bestOff, bestTurn);
  }

  /// Solves the rows of [a] (each n numbers, then the right-hand side); null when singular.
  static List<double>? _gauss(List<List<double>> a) {
    final n = a.length;
    for (var c = 0; c < n; c++) {
      var p = c;
      for (var r = c + 1; r < n; r++) {
        if (a[r][c].abs() > a[p][c].abs()) p = r;
      }
      if (a[p][c].abs() < 1e-18) return null;
      final row = a[c];
      a[c] = a[p];
      a[p] = row;
      for (var r = 0; r < n; r++) {
        if (r == c) continue;
        final k = a[r][c] / a[c][c];
        for (var j = c; j <= n; j++) {
          a[r][j] -= k * a[c][j];
        }
      }
    }
    return [for (var i = 0; i < n; i++) a[i][n] / a[i][i]];
  }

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
