/// What stands in the robot's way, from whatever measures distances: a LiDAR
/// (`/scan`) or any number of distance sensors (`/range`).
///
/// Nothing above this knows the kind of sensor. Each reading becomes a point
/// on the floor around the robot, and the question is always the same: how much
/// room is there between the robot's edge and the nearest point in the strip it
/// is about to drive over? So a new sensor only has to send `/range`; a bumper
/// (or one that tells a missing floor) sends 0 when it is touched.
///
/// Where each sensor sits comes from the `/sensor_info` of its device. Frame: the
/// robot's `base_link`; x forward, y left, z up, in m; angles in rad, yaw left
/// positive, pitch down positive. A sensor that looks down measures how far
/// along the floor, and does not take the floor itself for something in the way.
library;

import 'dart:math' as math;

/// Where a sensor sits and which way it looks.
class Mount {
  const Mount(this.name, {this.x = 0, this.y = 0, this.z = 0, this.yaw = 0, this.pitch = 0});

  /// The `header.frame_id` of what it sends.
  final String name;

  /// [z]: how high above the floor (0: not known); [pitch]: how far it looks down (rad).
  final double x, y, z, yaw, pitch;

  Map<String, dynamic> toJson() => {'name': name, 'x': x, 'y': y, 'z': z, 'yaw': yaw, 'pitch': pitch};

  /// A distance it measured ([r], m), as how far ahead on the floor that is;
  /// null when that is the floor itself (it looks down, and the floor is that
  /// far). 0 (touched, or no floor) stays 0.
  double? ahead(double r) {
    if (pitch <= 0 || r == 0) return r;
    if (z > 0 && r * math.sin(pitch) >= z * 0.9) return null; // the floor, not a wall
    return r * math.cos(pitch);
  }

  /// A device's own list; null when it is not in the form of `/sensor_info`.
  static List<Mount>? parse(Map raw) {
    final list = raw['sensors'];
    if (list is! List) return null;
    return [
      for (final s in list)
        if (s is Map && _name(s['name']) != null)
          Mount(_name(s['name'])!,
              x: _num(s['x']) ?? 0,
              y: _num(s['y']) ?? 0,
              z: _num(s['z']) ?? 0,
              yaw: _num(s['yaw']) ?? 0,
              pitch: (_num(s['pitch']) ?? 0).clamp(-math.pi / 2, math.pi / 2).toDouble())
    ];
  }

  static String? _name(Object? v) => v is String && v.isNotEmpty ? v : null;
}

/// How far the robot reaches from `base_link`, in m.
class BodySize {
  const BodySize({required this.front, required this.back, required this.left, required this.right});
  final double front, back, left, right;

  /// smabo with wheels, from its CAD (rounded up).
  static const smabo = BodySize(front: 0.07, back: 0.075, left: 0.08, right: 0.08);

  Map<String, dynamic> toJson() => {'front': front, 'back': back, 'left': left, 'right': right};

  /// Null unless all four are there and not all 0 (not told).
  static BodySize? parse(Object? raw) {
    if (raw is! Map) return null;
    final v = [for (final k in ['front', 'back', 'left', 'right']) _num(raw[k])];
    if (v.any((n) => n == null || n < 0) || v.every((n) => n == 0)) return null;
    return BodySize(front: v[0]!, back: v[1]!, left: v[2]!, right: v[3]!);
  }
}

/// The way ahead (or behind): see [Obstacles.look].
class Way {
  const Way(this.room, this.nearest, this.by);

  /// Between the robot's edge and the nearest thing (m; below 0 when they
  /// touch); null when nothing is seen.
  final double? room;

  /// The sensor that sees it.
  final String? nearest;

  /// The sensors that look that way and send data now. Empty: nothing looks.
  final Set<String> by;
}

/// One of the robot's four sides, the way it drives straight.
enum Toward {
  forward((1, 0)),
  back((-1, 0)),
  left((0, 1)),
  right((0, -1));

  const Toward(this.unit);

  /// The way, in `base_link` (x forward, y left).
  final (double, double) unit;

  /// From `base_link` to the robot's edge on that side.
  double edge(BodySize b) => switch (this) { forward => b.front, back => b.back, left => b.left, right => b.right };

  /// The robot's extent across the way: (rightmost, leftmost) seen going that way.
  (double, double) sides(BodySize b) => switch (this) {
        forward => (-b.right, b.left),
        back => (-b.left, b.right),
        left => (-b.front, b.back),
        right => (-b.back, b.front),
      };
}

class Obstacles {
  Obstacles({Duration Function()? clock}) : _clock = clock ?? _running();

  static Duration Function() _running() {
    final w = Stopwatch()..start();
    return () => w.elapsed;
  }

  final Duration Function() _clock;

  /// Older readings do not count: at [Motion.maxLinear] the robot goes 9 cm in
  /// this time, less than the room it keeps.
  static const fresh = Duration(milliseconds: 600);

  /// Things this near the robot's sides are in the way too (m).
  static const sideMargin = 0.02;

  /// The latest message of each sensor: (device, name) → (message, when).
  final Map<(Object, String), (Map, Duration)> _scans = {}, _ranges = {};
  Map<(Object, String), Mount> _mounts = const {};

  void onMounts(Map<Object, List<Mount>> byDevice) => _mounts = {
        for (final e in byDevice.entries)
          for (final m in e.value) (e.key, m.name): m
      };

  void onScan(Object from, Map msg) => _scans[(from, _frame(msg) ?? 'lidar')] = (msg, _clock());

  void onRange(Object from, Map msg) {
    final name = _frame(msg);
    // null: nothing in reach; anything else that is not a number says nothing
    if (name == null || !msg.containsKey('range') || (msg['range'] != null && _num(msg['range']) == null)) return;
    _ranges[(from, name)] = (msg, _clock());
  }

  void onDeviceGone(Object device) {
    _scans.removeWhere((k, _) => identical(k.$1, device));
    _ranges.removeWhere((k, _) => identical(k.$1, device));
  }

  /// What each distance sensor reads now: m, or null when it sees nothing.
  Map<String, double?> get readings => {
        for (final e in _ranges.entries)
          if (_clock() - e.value.$2 <= fresh) e.key.$2: _distance(e.value.$1)
      };

  /// The sensors that send data now.
  Set<String> get sending => {
        for (final m in [_scans, _ranges])
          for (final e in m.entries)
            if (_clock() - e.value.$2 <= fresh) e.key.$2
      };

  bool get hasRanges => _ranges.isNotEmpty;

  /// The strip the robot drives over going straight [forward] or back.
  Way look({required bool forward, BodySize body = BodySize.smabo}) =>
      lookToward(forward ? Toward.forward : Toward.back, body: body);

  /// The strip the robot drives over going straight [toward] one of its four
  /// sides (sideways too, for a base that moves sideways).
  Way lookToward(Toward toward, {BodySize body = BodySize.smabo}) {
    // along: how far a point is that way; across: to the left of the way
    final (dx, dy) = toward.unit;
    final edge = toward.edge(body);
    final (lo, hi) = toward.sides(body);
    final now = _clock();
    final by = <String>{};
    double? room;
    String? nearest;

    void point(String name, double x, double y, {required bool inside}) {
      final across = -x * dy + y * dx;
      if (across > hi + sideMargin || across < lo - sideMargin) return;
      final r = x * dx + y * dy - edge;
      if (!inside && r < 0) return; // the robot's own parts, or behind it
      if (room == null || r < room!) {
        room = r;
        nearest = name;
      }
    }

    double facing(double a) => math.cos(a) * dx + math.sin(a) * dy; // 1: looks that way

    for (final MapEntry(:key, value: (msg, at)) in _scans.entries) {
      if (now - at > fresh) continue;
      final from = _num(msg['angle_min']), step = _num(msg['angle_increment']), ranges = msg['ranges'];
      if (from == null || step == null || ranges is! List) continue;
      final m = _mounts[key] ?? Mount(key.$2);
      final lo = _num(msg['range_min']) ?? 0, hi = _num(msg['range_max']) ?? double.infinity;
      var looks = false, sees = false;
      for (var i = 0; i < ranges.length; i++) {
        final a = m.yaw + from + i * step;
        if (facing(a) > 0.9) looks = true;
        final r = _num(ranges[i]);
        if (r == null || r <= 0 || r < lo || r > hi) continue; // no return
        sees = true;
        point(key.$2, m.x + r * math.cos(a), m.y + r * math.sin(a), inside: false);
      }
      if (looks && sees) by.add(key.$2); // one that gets nothing back at all is covered or broken
    }

    for (final MapEntry(:key, value: (msg, at)) in _ranges.entries) {
      if (now - at > fresh) continue;
      // one whose place is not told is taken to look forward from the front
      final m = _mounts[key] ?? Mount(key.$2, x: body.front, yaw: 0);
      if (facing(m.yaw) < 0.5) continue; // looks elsewhere
      by.add(key.$2);
      final r = _ahead(m, msg);
      if (r == null) continue;
      final half = (_num(msg['field_of_view']) ?? 0).clamp(0, math.pi) / 2;
      for (final a in {m.yaw - half, m.yaw, m.yaw + half}) {
        point(key.$2, m.x + r * math.cos(a), m.y + r * math.sin(a), inside: true);
      }
    }
    return Way(room, nearest, by);
  }

  /// All around, for a turn on the spot: the robot's corners sweep a circle
  /// round `base_link`. [Way.room] is between that circle and the nearest
  /// thing (below 0: inside it); [Way.by] is every sensor that sends now,
  /// whichever way it looks.
  Way lookAround({BodySize body = BodySize.smabo}) {
    final reach = [
      for (final x in [body.front, body.back])
        for (final y in [body.left, body.right]) math.sqrt(x * x + y * y)
    ].reduce(math.max);
    bool onBody(double x, double y) => x < body.front && x > -body.back && y < body.left && y > -body.right;
    final now = _clock();
    final by = <String>{};
    double? room;
    String? nearest;

    void point(String name, double x, double y) {
      final r = math.sqrt(x * x + y * y) - reach;
      if (room == null || r < room!) {
        room = r;
        nearest = name;
      }
    }

    for (final MapEntry(:key, value: (msg, at)) in _scans.entries) {
      if (now - at > fresh) continue;
      final from = _num(msg['angle_min']), step = _num(msg['angle_increment']), ranges = msg['ranges'];
      if (from == null || step == null || ranges is! List) continue;
      final m = _mounts[key] ?? Mount(key.$2);
      final lo = _num(msg['range_min']) ?? 0, hi = _num(msg['range_max']) ?? double.infinity;
      var sees = false;
      for (var i = 0; i < ranges.length; i++) {
        final r = _num(ranges[i]);
        if (r == null || r <= 0 || r < lo || r > hi) continue;
        sees = true;
        final a = m.yaw + from + i * step;
        final x = m.x + r * math.cos(a), y = m.y + r * math.sin(a);
        if (!onBody(x, y)) point(key.$2, x, y); // the robot's own parts
      }
      if (sees) by.add(key.$2);
    }

    for (final MapEntry(:key, value: (msg, at)) in _ranges.entries) {
      if (now - at > fresh) continue;
      final m = _mounts[key] ?? Mount(key.$2, x: body.front);
      by.add(key.$2);
      final r = _ahead(m, msg);
      if (r == null) continue;
      final half = (_num(msg['field_of_view']) ?? 0).clamp(0, math.pi) / 2;
      for (final a in {m.yaw - half, m.yaw, m.yaw + half}) {
        point(key.$2, m.x + r * math.cos(a), m.y + r * math.sin(a));
      }
    }
    return Way(room, nearest, by);
  }

  /// How far ahead on the floor a `/range` reading is: null when it sees nothing, or the floor.
  static double? _ahead(Mount m, Map msg) {
    final r = _distance(msg);
    return r == null ? null : m.ahead(r);
  }

  static double? _distance(Map msg) {
    final r = _num(msg['range']), hi = _num(msg['max_range']);
    return r == null || r < 0 || (hi != null && hi > 0 && r >= hi) ? null : r;
  }

  static String? _frame(Map msg) {
    final h = msg['header'];
    final f = h is Map ? h['frame_id'] : null;
    return f is String && f.isNotEmpty ? f : null;
  }
}

double? _num(Object? v) => v is num && v.isFinite ? v.toDouble() : null;
