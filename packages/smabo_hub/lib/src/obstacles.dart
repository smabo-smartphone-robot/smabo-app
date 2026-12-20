/// What stands in the robot's way, from whatever measures distances: a LiDAR
/// (`/scan`) or any number of distance sensors (`/range`).
///
/// Nothing above this knows the kind of sensor. Each reading becomes a point
/// on the floor around the robot, and the question is always the same: how much
/// room is there between the robot's edge and the nearest point in the strip it
/// is about to drive over? So a new sensor only has to send `/range`; a bumper
/// (or one that tells a missing floor) sends 0 when it is touched.
///
/// Where each sensor sits comes from `/sensor_info`: made from the ESP32's
/// `/config`, or told by the device itself (`/esp32/sensor_info`). Frame: the
/// robot's `base_link`; x forward, y left, in m; angles in rad, left positive.
library;

import 'dart:math' as math;

/// Where a sensor sits and which way it looks.
class Mount {
  const Mount(this.name, {this.x = 0, this.y = 0, this.yaw = 0});

  /// The `header.frame_id` of what it sends.
  final String name;
  final double x, y, yaw;

  Map<String, dynamic> toJson() => {'name': name, 'x': x, 'y': y, 'yaw': yaw};

  /// A device's own list; null when it is not in the form of `/sensor_info`.
  static List<Mount>? parse(Map raw) {
    final list = raw['sensors'];
    if (list is! List) return null;
    return [
      for (final s in list)
        if (s is Map && _name(s['name']) != null)
          Mount(_name(s['name'])!, x: _num(s['x']) ?? 0, y: _num(s['y']) ?? 0, yaw: _num(s['yaw']) ?? 0)
    ];
  }

  /// From the ESP32's settings: the LiDAR and the sensors turned on.
  static List<Mount> fromEsp32(Map cfg) {
    final modes = cfg['modes'], lidar = cfg['lidar'], sensors = cfg['sensors'];
    return [
      if (modes is Map && modes['lidar'] == true && lidar is Map && _name(lidar['frame_id']) != null)
        Mount(_name(lidar['frame_id'])!, x: _num(lidar['x']) ?? 0, y: _num(lidar['y']) ?? 0),
      if (sensors is Map)
        for (final e in sensors.entries)
          if (e.value case final Map s when s['enabled'] != false && s['driver'] is String)
            Mount('${e.key}',
                x: _num(s['x']) ?? 0, y: _num(s['y']) ?? 0, yaw: (_num(s['yaw_deg']) ?? 0) * math.pi / 180),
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

  bool get hasRanges => _ranges.isNotEmpty;

  /// The strip the robot drives over going straight [forward] or back.
  Way look({required bool forward, BodySize body = BodySize.smabo}) {
    final sign = forward ? 1.0 : -1.0;
    final edge = forward ? body.front : body.back;
    final now = _clock();
    final by = <String>{};
    double? room;
    String? nearest;

    void point(String name, double x, double y, {required bool inside}) {
      if (y > body.left + sideMargin || y < -body.right - sideMargin) return;
      final r = x * sign - edge;
      if (!inside && r < 0) return; // the robot's own parts, or behind it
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
      var looks = false, sees = false;
      for (var i = 0; i < ranges.length; i++) {
        final a = m.yaw + from + i * step;
        if (math.cos(a) * sign > 0.9) looks = true;
        final r = _num(ranges[i]);
        if (r == null || r <= 0 || r < lo || r > hi) continue; // no return
        sees = true;
        point(key.$2, m.x + r * math.cos(a), m.y + r * math.sin(a), inside: false);
      }
      if (looks && sees) by.add(key.$2); // one that gets nothing back at all is covered or broken
    }

    for (final MapEntry(:key, value: (msg, at)) in _ranges.entries) {
      if (now - at > fresh) continue;
      final m = _mounts[key] ?? Mount(key.$2, x: edge * sign, yaw: 0);
      if (math.cos(m.yaw) * sign < 0.5) continue; // looks elsewhere
      by.add(key.$2);
      final r = _distance(msg);
      if (r == null) continue;
      final half = (_num(msg['field_of_view']) ?? 0).clamp(0, math.pi) / 2;
      for (final a in {m.yaw - half, m.yaw, m.yaw + half}) {
        point(key.$2, m.x + r * math.cos(a), m.y + r * math.sin(a), inside: true);
      }
    }
    return Way(room, nearest, by);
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
