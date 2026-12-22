/// What the robot senses already, in words an LLM can use: what smabo-app's
/// image processing finds (`/vision/detections`), the room around the robot
/// (the LiDAR's `/scan`), how the phone is held (`/imu/data`) and where it is
/// (`/gps/fix`). Only the newest message of each is kept (of the IMU, the last
/// second), and it is worked out when a tool asks for it. Nothing here starts a sensor or changes
/// its settings.
library;

import 'dart:collection';
import 'dart:convert';
import 'dart:math' as math;

import '../obstacles.dart';
import 'tools.dart';

class SenseTools {
  static const findings = 'get_detections';
  static const distances = 'get_distances';
  static const posture = 'get_posture';
  static const location = 'get_location';

  static const all = {findings, distances, posture, location};
}

class Senses {
  Senses({Duration Function()? clock, Obstacles? obstacles})
      : _clock = clock ?? _running(),
        _obstacles = obstacles ?? Obstacles(clock: clock);

  static Duration Function() _running() {
    final w = Stopwatch()..start();
    return () => w.elapsed;
  }

  final Duration Function() _clock;
  final Obstacles _obstacles;

  /// Older than this is not what is there now (the image processing runs at 1
  /// to 10 pictures a second, a LiDAR at about 10 turns).
  static const fresh = Duration(milliseconds: 2500);

  /// A phone that stands still may get a new GPS fix only now and then.
  static const freshFix = Duration(seconds: 60);

  /// The stretch of IMU samples [posture] looks at.
  static const imuWindow = Duration(seconds: 1);

  /// The most things told at once (the largest first).
  static const maxThings = 10;

  Map? _config, _detections, _scan;
  Duration _seenAt = Duration.zero, _scanAt = Duration.zero;
  Object? _scanFrom;
  Map? _fix;
  Duration _fixAt = Duration.zero;

  /// When, the acceleration (m/s², the phone's axes) and how fast it turns (rad/s).
  final Queue<(Duration, double, double, double, double)> _imu = Queue();

  // ── what comes in ───────────────────────────────────────────────────────
  /// `/vision/config` (its data). What was found under other settings is dropped.
  void onVisionConfig(Map config) {
    _config = config;
    _detections = null;
  }

  void onDetections(Map msg) {
    _detections = msg;
    _seenAt = _clock();
  }

  /// Whoever sent [topic] is gone.
  void onGone(String topic) {
    switch (topic) {
      case '/vision/config':
        _config = _detections = null;
      case '/vision/detections':
        _detections = null;
      case '/imu/data':
        _imu.clear();
      case '/gps/fix':
        _fix = null;
    }
  }

  /// `/imu/data`, up to a few hundred a second.
  void onImu(Map msg) {
    final a = msg['linear_acceleration'], g = msg['angular_velocity'];
    if (a is! Map || g is! Map) return;
    final v = [for (final m in [a, g]) for (final k in const ['x', 'y', 'z']) _num(m[k])];
    if (v.contains(null)) return;
    final now = _clock();
    _imu.add((now, v[0]!, v[1]!, v[2]!, math.sqrt(v[3]! * v[3]! + v[4]! * v[4]! + v[5]! * v[5]!)));
    while (now - _imu.first.$1 > imuWindow) {
      _imu.removeFirst();
    }
  }

  /// `/gps/fix`.
  void onGps(Map msg) {
    final status = msg['status'];
    if (status is Map && (_num(status['status']) ?? 0) < 0) return; // no fix
    if (_num(msg['latitude']) == null || _num(msg['longitude']) == null) return;
    _fix = msg;
    _fixAt = _clock();
  }

  /// `/scan` from the device [from].
  void onScan(Object from, Map msg) {
    _scan = msg;
    _scanFrom = from;
    _scanAt = _clock();
  }

  void onDeviceGone(Object device) {
    if (identical(device, _scanFrom)) _scan = _scanFrom = null;
  }

  // ── the tools ───────────────────────────────────────────────────────────
  static const _meta = {'smabo/moves': false, 'smabo/timeout_s': 5};
  static const _noArgs = {'type': 'object', 'properties': <String, dynamic>{}};

  static final detectionsDef = ToolDef(
    SenseTools.findings,
    'Read what the robot\'s image processing finds in the camera\'s picture right now: AR markers, QR codes, '
        'things of one colour or faces, whichever kind a person has chosen on the Vision screen. '
        'Gives where each is in the picture and its direction from the camera. '
        'It cannot tell how far away a thing is.',
    _noArgs,
    _meta,
  );

  static final distancesDef = ToolDef(
    SenseTools.distances,
    'Read how far it is to the nearest thing around the robot: in eight directions from its LiDAR, '
        'and from each distance sensor it has. '
        'A LiDAR sees only at its own height: lower or higher things, steps and glass are missed.',
    _noArgs,
    _meta,
  );

  static final postureDef = ToolDef(
    SenseTools.posture,
    'Read how the phone that is the robot\'s face is held, from its motion sensor: which way the screen faces, '
        'which edge is up, and whether it is still or being moved. '
        'Use it to tell whether the robot lies on its back or face, stands on its side, or is being carried or shaken. '
        'It cannot tell the compass direction.',
    _noArgs,
    _meta,
  );

  static final locationDef = ToolDef(
    SenseTools.location,
    'Read where in the world the robot is, from the phone\'s GPS: latitude, longitude and how far off they may be. '
        'Good for the town or the park, not for the place in a room. '
        'Call it only when the person asks about the place.',
    _noArgs,
    _meta,
  );

  /// The LiDAR sends data now.
  bool get scanning => _scan != null && _clock() - _scanAt <= fresh;

  /// The phone has sent IMU samples, or a fix, since it connected.
  bool get hasImu => _imu.isNotEmpty;
  bool get hasFix => _fix != null;

  bool get visionOn => _config?['enabled'] == true && _config?['mode'] is String && _config!['mode'] != 'off';

  /// A LiDAR has sent something since its device connected.
  bool get hasScan => _scan != null;

  /// What the image processing found.
  ToolResult detections() {
    if (!visionOn) return ToolResult.rejected(ToolReason.visionOff);
    final msg = _detections;
    final age = _clock() - _seenAt;
    if (msg == null || age > fresh) return ToolResult.aborted(ToolReason.nothingFromCamera);
    final w = _num(msg['source_img_width']), h = _num(msg['source_img_height']);
    final list = msg['detections'];
    if (w == null || h == null || w <= 0 || h <= 0 || list is! List) {
      return ToolResult.aborted(ToolReason.nothingFromCamera);
    }
    final hfov = ((_num(_config!['hfov_deg']) ?? 60).clamp(1, 170)) * math.pi / 180;
    final things = <(double, Map<String, dynamic>)>[];
    for (final d in list) {
      final t = _thing(d, w, h, hfov);
      if (t != null) things.add(t);
    }
    things.sort((a, b) => b.$1.compareTo(a.$1));
    return ToolResult.ok(jsonEncode({
      'looking_for': _lookingFor(),
      'found': [for (final t in things.take(maxThings)) t.$2],
      if (things.length > maxThings) 'smaller_ones_left_out': things.length - maxThings,
      if (things.isNotEmpty)
        'note': 'angle_deg is about how far to turn to face it (as in the tool turn: positive is left), '
            'if the camera faces the robot\'s front',
    }));
  }

  String _lookingFor() => switch (_config!['mode']) {
        'aruco' => 'AR markers',
        'qr' => 'QR codes',
        'face' => 'faces',
        'color' => 'things of the colour ${_config!['color_rgb'] == null ? _config!['color'] : 'chosen on the Vision screen'}',
        final m => '$m',
      };

  (double, Map<String, dynamic>)? _thing(Object? d, double w, double h, double hfov) {
    if (d is! Map || d['bbox'] is! Map) return null;
    final box = d['bbox'] as Map;
    final centre = box['center'] is Map ? (box['center'] as Map)['position'] : null;
    if (centre is! Map) return null;
    final cx = _num(centre['x']), cy = _num(centre['y']);
    final sx = _num(box['size_x']), sy = _num(box['size_y']);
    if (cx == null || cy == null || sx == null || sy == null) return null;
    final results = d['results'];
    final first = results is List && results.isNotEmpty ? results.first : null;
    final hyp = first is Map ? first['hypothesis'] : null;
    final id = hyp is Map ? '${hyp['class_id']}' : '';
    final across = (cx - w / 2) / (w / 2); // -1 the left edge, 1 the right
    final down = (cy - h / 2) / (h / 2);
    final area = sx * sy / (w * h);
    final side = across < -1 / 3 ? 'left' : (across > 1 / 3 ? 'right' : 'centre');
    final height = down < -1 / 3 ? 'top' : (down > 1 / 3 ? 'bottom' : 'middle');
    return (
      area,
      {
        switch (_config!['mode']) { 'aruco' => 'marker_id', 'qr' => 'qr_text', _ => 'what' }:
            id.length > 300 ? '${id.substring(0, 300)}…' : id,
        'in_picture': '$height $side',
        'angle_deg': (-math.atan(across * math.tan(hfov / 2)) * 180 / math.pi).round(),
        'fills_percent': _round(area * 100, 1),
      }
    );
  }

  static const _directions = [
    'front', 'front_left', 'left', 'back_left', 'back', 'back_right', 'right', 'front_right', //
  ];

  /// How far the nearest thing is, all around.
  ToolResult distances() {
    final sensors = {
      for (final e in _obstacles.readings.entries) e.key: e.value == null ? 'nothing_seen' : _round(e.value!, 2)
    };
    final msg = _scan;
    if (msg == null || _clock() - _scanAt > fresh) {
      return sensors.isEmpty
          ? ToolResult.aborted(ToolReason.nothingFromLidar)
          : ToolResult.ok(jsonEncode({'sensors_m': sensors, 'note': 'Each is one distance sensor, measured from the sensor.'}));
    }
    final from = _num(msg['angle_min']), step = _num(msg['angle_increment']);
    final ranges = msg['ranges'];
    if (from == null || step == null || ranges is! List || ranges.isEmpty) {
      return ToolResult.aborted(ToolReason.nothingFromLidar);
    }
    final lo = _num(msg['range_min']) ?? 0, hi = _num(msg['range_max']) ?? double.infinity;
    final looked = List.filled(8, false);
    final nearest = List<double?>.filled(8, null);
    for (var i = 0; i < ranges.length; i++) {
      // 0 is the front, counter-clockwise (REP-103), whichever way the rays are listed
      final s = ((from + i * step) / (math.pi / 4)).round() % 8;
      looked[s] = true;
      final r = _num(ranges[i]);
      if (r == null || r <= 0 || r < lo || r > hi) continue; // no return
      if (nearest[s] == null || r < nearest[s]!) nearest[s] = r;
    }
    return ToolResult.ok(jsonEncode({
      'nearest_m': {
        for (var s = 0; s < 8; s++)
          _directions[s]: nearest[s] != null ? _round(nearest[s]!, 2) : (looked[s] ? 'no_echo' : 'not_measured')
      },
      if (hi.isFinite) 'reaches_m': hi,
      if (sensors.isNotEmpty) 'sensors_m': sensors,
      'note': 'Each direction is 45 degrees wide. Measured from the LiDAR, not from the robot\'s edge. '
          'no_echo is not proof that it is free: too near, too far, or a surface that does not reflect.',
    }));
  }

  /// How the phone is held. Its axes: x to the right edge, y to the top edge,
  /// z out of the screen. At rest the accelerometer points up.
  ToolResult posture() {
    if (_imu.isEmpty || _clock() - _imu.last.$1 > fresh) return ToolResult.aborted(ToolReason.nothingFromImu);
    var x = 0.0, y = 0.0, z = 0.0, turning = 0.0;
    for (final (_, ax, ay, az, g) in _imu) {
      x += ax;
      y += ay;
      z += az;
      turning = math.max(turning, g);
    }
    final n = _imu.length;
    (x, y, z) = (x / n, y / n, z / n);
    var jolt = 0.0;
    for (final (_, ax, ay, az, _) in _imu) {
      jolt = math.max(jolt, math.sqrt(math.pow(ax - x, 2) + math.pow(ay - y, 2) + math.pow(az - z, 2)));
    }
    final size = math.sqrt(x * x + y * y + z * z);
    if (size < 1) return ToolResult.aborted(ToolReason.nothingFromImu); // falling, or no reading
    final up = math.asin((z / size).clamp(-1.0, 1.0)) * 180 / math.pi;
    final turningDeg = turning * 180 / math.pi;
    // which edge is up: clockwise from the top edge, as seen on the screen
    final edge = math.atan2(x, y) * 180 / math.pi;
    final nearest = (edge / 90).round();
    return ToolResult.ok(jsonEncode({
      'screen_faces': up > 60
          ? 'up (lying on its back)'
          : up < -60
              ? 'down (lying on its face)'
              : up > 20
                  ? 'ahead and up'
                  : (up < -20 ? 'ahead and down' : 'ahead'),
      'screen_up_deg': up.round(),
      if (up.abs() <= 60) ...{
        'upper_edge': const ['top', 'right', 'bottom', 'left'][nearest % 4],
        'leans_sideways_deg': (edge - nearest * 90).abs().round(),
      },
      'movement': turningDeg > 100 || jolt > 6
          ? 'shaken or moved fast'
          : (turningDeg > 5 || jolt > 0.7 ? 'moving' : 'still'),
      'turning_deg_per_s': turningDeg.round(),
      'note': 'screen_up_deg: 0 = the screen faces straight ahead, 90 = the ceiling, -90 = the floor. '
          'This is the phone, not the body: how it stands when all is well differs from robot to robot.',
    }));
  }

  /// Where the phone is.
  ToolResult location() {
    final msg = _fix;
    final age = _clock() - _fixAt;
    if (msg == null || age > freshFix) return ToolResult.aborted(ToolReason.nothingFromGps);
    final cov = msg['position_covariance'];
    final c = cov is List && cov.isNotEmpty ? _num(cov.first) : null;
    final known = _num(msg['position_covariance_type']) != 0;
    return ToolResult.ok(jsonEncode({
      'latitude': _round(_num(msg['latitude'])!, 6),
      'longitude': _round(_num(msg['longitude'])!, 6),
      if (c != null && c > 0 && known) 'may_be_off_by_m': math.sqrt(c).ceil(),
      'measured_s_ago': age.inSeconds,
    }));
  }

  static double? _num(Object? v) => v is num && v.isFinite ? v.toDouble() : null;
  static double _round(double v, int digits) => double.parse(v.toStringAsFixed(digits));
}
