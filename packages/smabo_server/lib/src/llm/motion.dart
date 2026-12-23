/// smabo's own moving tools: drive a distance, turn by an angle, turn a servo,
/// move the tip of an arm by a distance, open and close its gripper, turn a
/// joint that is moved by its speed for a while.
///
/// What the robot can do decides which are offered: `turn` only to a base that
/// turns on the spot (no `min_turning_radius`), `move_sideways` only to one
/// that tells `max_lateral`, `spin_joint` only for joints with `command:
/// velocity`. The others leave those joints alone.
///
/// The LLM only says what it wants ("30 cm forward"); how to get there is
/// decided here, never by the LLM:
///
///   * one finite motion per call, at most [maxDistance] / [maxTurnDeg], at
///     low speed ([maxLinear], [maxAngular], [servoSpeedDeg]) whatever the
///     LLM asks for
///   * the distance comes from the odometry (the device's own `/odom`) when the
///     robot measures it, else from the time (then it is only an estimate,
///     and the result says so)
///   * it ends early, with a stop sent at once, when someone asks ([abort]),
///     the wheels do not turn, or the encoders fall silent
///   * driving straight, it slows down for and stops [keepRoom] before what any
///     distance sensor sees (obstacles.dart); turning on the spot, it stops when
///     something comes within [turnRoom] of the circle its corners sweep. It
///     does not go around
///   * a drive command is sent every [tick]: if the server itself stops, the
///     smabo-mcu stops the motors by its own timeout (`dc.cmd_timeout`)
///
/// Whether a moving tool may run at all is the tool layer's business (tools.dart).
/// Without a distance sensor nothing is seen, and the result says so. An arm only keeps
/// out of the robot's own body, where its shape tells that (arm.dart).
library;

import 'dart:async';
import 'dart:math' as math;

import '../arm.dart';
import '../frames.dart' as frames;
import '../joints.dart';
import '../mobile_robot.dart';
import '../obstacles.dart';
import 'tools.dart';

class MotionTools {
  static const move = 'move';
  static const turn = 'turn';
  static const moveSideways = 'move_sideways';
  static const moveServo = 'move_servo';
  static const moveArm = 'move_arm';
  static const moveArmTo = 'move_arm_to';
  static const setGripper = 'set_gripper';
  static const spinJoint = 'spin_joint';

  static const all = {move, turn, moveSideways, moveServo, moveArm, moveArmTo, setGripper, spinJoint};
}

class Motion {
  /// [send]: hands on a frame (a publish).
  Motion({required this.send, Obstacles? obstacles, this.tick = const Duration(milliseconds: 50)})
      : _obstacles = obstacles ?? Obstacles();

  final void Function(String frame) send;
  final Duration tick;
  final Obstacles _obstacles;

  static const maxDistance = 1.0; // m
  static const maxTurnDeg = 360.0;
  static const maxLinear = 0.15; // m/s
  static const maxAngular = 1.0; // rad/s
  static const servoSpeedDeg = 60.0; // deg/s
  static const keepRoom = 0.10; // m, left between the robot and what is in its way
  static const turnRoom = 0.03; // m, left between what the corners sweep in a turn and what is near
  static const maxArmStep = 0.2; // m, each way
  static const armSpeed = 0.1; // m/s, the tip
  static const _slideSpeed = 0.05; // m/s, a sliding joint
  static const maxSpinSeconds = 10.0;

  // Below these the motors may not turn at all.
  static const _minLinear = 0.05, _minAngular = 0.4;

  /// How long the wheels may stand still (or the encoders be silent) before giving up.
  static const stallAfter = Duration(milliseconds: 1500);

  MobileRobot? _robot; // null: not known
  (double, double, double)? _pose; // from the odometry: m, m, rad
  JointList _list = const JointList([], enabled: false);
  final Map<String, double> _joints = {}; // deg
  double _forward = 0, _side = 0, _turned = 0; // since the motion began: m (side: + left), rad
  final _clock = Stopwatch()..start();
  Duration _lastOdom = Duration.zero;

  /// The tool running now, and why it should end.
  String? _running;
  String? _abort;

  bool get moving => _running != null;
  bool get driving =>
      _running == MotionTools.move || _running == MotionTools.turn || _running == MotionTools.moveSideways;
  bool get movingServo => moving && !driving;

  // ── what the robot says ─────────────────────────────────────────────────
  void onMobileRobot(MobileRobot? robot) => _robot = robot;

  void onJoints(JointList list) => _list = list;

  void onJointStates(Map msg) {
    final names = msg['name'], pos = msg['position'];
    if (names is! List || pos is! List) return;
    for (var i = 0; i < names.length && i < pos.length; i++) {
      if (names[i] is String && pos[i] is num) {
        _joints[names[i] as String] = (pos[i] as num) * 180 / math.pi;
      }
    }
  }

  void onOdom((double, double, double) now) {
    final was = _pose;
    _pose = now;
    _lastOdom = _clock.elapsed;
    if (was == null) return;
    final turned = math.atan2(math.sin(now.$3 - was.$3), math.cos(now.$3 - was.$3));
    final heading = was.$3 + turned / 2;
    _forward += (now.$1 - was.$1) * math.cos(heading) + (now.$2 - was.$2) * math.sin(heading);
    _side += -(now.$1 - was.$1) * math.sin(heading) + (now.$2 - was.$2) * math.cos(heading);
    _turned += turned;
  }

  void onRobotGone() {
    abort(ToolReason.noRobot);
    _robot = null;
    _pose = null;
    _list = const JointList([], enabled: false);
    _joints.clear();
  }

  /// encoder (its movement is measured), dc (it is not) or off; null when the
  /// robot is not known yet.
  String? get driveMode {
    final b = _robot;
    if (b == null) return null;
    return !b.enabled ? 'off' : (b.measured ? 'encoder' : 'dc');
  }

  bool get servosOn => _list.enabled;

  /// Every joint says where it really is.
  bool get readsPositions => _servos.isNotEmpty && _servos.values.every((j) => j.readsPosition);

  /// The servos in use and their angles (deg; null when not known).
  Map<String, double?> get servoAngles => {for (final n in _servos.keys) n: _angle(n)};

  // Sliding joints are left out: the tool speaks in degrees. So are those
  // without a position (spin_joint moves them).
  Map<String, Joint> get _servos => {
        for (final j in _list.joints)
          if (j.enabled && j.revolute && !j.continuous && !j.velocity) j.name: j
      };

  /// The joints moved by their speed (`/joint_command`).
  Map<String, Joint> get _spinners => {
        for (final j in _list.joints)
          if (j.enabled && j.velocity) j.name: j
      };

  double? _angle(String joint) {
    final now = _joints[joint];
    if (now != null) return now;
    final spec = _servos[joint];
    return spec?.lastDeg ?? spec?.homeDeg;
  }

  // ── the tools ───────────────────────────────────────────────────────────
  static const _meta = {'smabo/moves': true};

  /// Every moving tool, also those that cannot be used now.
  List<ToolDef> get all =>
      [_moveDef, _turnDef, _sideDef, _servoDef(), _armDef(), _armToDef(), _gripperDef(), _spinDef()];

  /// The base moves sideways (it tells `max_lateral`).
  bool get movesSideways => _robot?.maxLateral != null;

  /// The base turns on the spot (it tells no `min_turning_radius`; a car-like one cannot).
  bool get turnsOnSpot => _robot?.minTurningRadius == null;

  /// The ones the robot can do now (the parts they need are there and on).
  List<ToolDef> get usable => [
        if (driveMode == 'encoder' || driveMode == 'dc') ...[
          _moveDef,
          if (turnsOnSpot) _turnDef,
          if (movesSideways) _sideDef,
        ],
        if (servosOn && _servos.isNotEmpty) _servoDef(),
        if (servosOn && _spinners.isNotEmpty) _spinDef(),
        if (servosOn && _arms.isNotEmpty) ...[_armDef(), _armToDef()],
        if (servosOn && _grippers.isNotEmpty) _gripperDef(),
      ];

  // ── the arms ────────────────────────────────────────────────────────────
  Map<String, Joint> get _powered => {
        for (final j in _list.joints)
          if (j.enabled && !j.continuous && !j.velocity) j.name: j
      };

  /// The arms whose joints are all there and powered.
  Map<String, ArmShape> get _arms {
    final on = _powered;
    return {for (final a in _list.arms) if (a.joints.every(on.containsKey)) a.name: a};
  }

  Map<String, ArmShape> get _grippers {
    final on = _powered;
    return {for (final a in _list.arms) if (on.containsKey(a.gripper?.joint)) a.name: a};
  }

  /// Where a joint is (rad, or m when it slides); null when not known.
  double? _at(Joint j) {
    final now = _joints[j.name];
    return now == null ? j.last ?? j.home : now * math.pi / 180;
  }

  Map<String, double>? _armAt(ArmShape a) {
    final on = _powered;
    final at = {for (final n in a.joints) n: _at(on[n]!)};
    return at.values.contains(null) ? null : at.cast<String, double>();
  }

  ArmSolver _solver(ArmShape a) => ArmSolver(a, _powered);

  static String _point(Vec p) =>
      'forward ${p.$1.toStringAsFixed(3)}, left ${p.$2.toStringAsFixed(3)}, up ${p.$3.toStringAsFixed(3)} m';

  double? _openPercent(ArmShape a) {
    final g = a.gripper!;
    final at = _at(_powered[g.joint]!);
    return at == null || g.open == g.closed ? null : ((at - g.closed) / (g.open - g.closed) * 100).clamp(0, 100).toDouble();
  }

  /// For `get_status`.
  Map<String, dynamic> get armStatus {
    if (!servosOn) return const {};
    double r(double v) => double.parse(v.toStringAsFixed(3));
    final arms = _arms, grippers = _grippers;
    return {
      for (final a in {...arms, ...grippers}.values)
        a.name: {
          if (arms.containsKey(a.name))
            if (_armAt(a) case final at?)
              if (_solver(a).pose(at) case final p) ...{
                'tip_m': {'forward': r(p.at.$1), 'left': r(p.at.$2), 'up': r(p.at.$3)},
                'tip_points': {
                  'forward': double.parse(p.point.$1.toStringAsFixed(2)),
                  'left': double.parse(p.point.$2.toStringAsFixed(2)),
                  'up': double.parse(p.point.$3.toStringAsFixed(2)),
                },
              },
          if (grippers.containsKey(a.name)) 'gripper_open_percent': _openPercent(a)?.round(),
        }
    };
  }

  /// Where the tip of [arm] is now (m, the robot's directions), for a camera on it; null when not known.
  Map<String, double>? tipOf(Object? arm) {
    final a = servosOn ? _arms[arm] : null;
    final at = a == null ? null : _armAt(a);
    if (a == null || at == null) return null;
    final p = _solver(a).pose(at).at;
    double r(double v) => double.parse(v.toStringAsFixed(3));
    return {'forward': r(p.$1), 'left': r(p.$2), 'up': r(p.$3)};
  }

  static Map<String, dynamic> _whichArm(Map<String, ArmShape> arms) => {
        if (arms.length > 1) 'arm': {'type': 'string', 'enum': arms.keys.toList(), 'description': 'Which arm'}
      };
  static const _photo = {
    'photo': {
      'type': 'boolean',
      'description': 'true: also take a photo with the robot\'s camera after the move and look at it '
          '(needs the permission to see the camera; the camera may not see the arm)',
    }
  };

  /// The most joints any arm has that moves its tip.
  int get _armJoints => _arms.values.fold(0, (n, a) => math.max(n, a.joints.length));

  /// `point` and `twist_deg`, for arms with joints enough to choose them.
  Map<String, dynamic> _poseArgs() {
    final n = _armJoints;
    return {
      if (ArmSolver.canPoint(n))
        'point': {
          'type': 'string',
          'enum': pointings.keys.toList(),
          'description': 'Which way the gripper points when it gets there (the robot\'s own directions). '
              'Leave it out to let it point any way.${ArmSolver.canTwist(n) ? '' : ' Some places cannot be reached pointing some ways'}',
        },
      if (ArmSolver.canTwist(n))
        'twist_deg': {
          'type': 'number',
          'minimum': -180,
          'maximum': 180,
          'description': 'Degrees to twist the gripper about the way it points, from how it is now; positive is counter-clockwise looking from behind it',
        },
    };
  }

  String _poseText() {
    final n = _armJoints;
    return ArmSolver.canTwist(n)
        ? 'It can choose which way the gripper points and how it is twisted. '
        : ArmSolver.canPoint(n)
            ? 'It can choose which way the gripper points, at some places. '
            : 'It cannot choose which way the gripper points. ';
  }

  ToolDef _armToDef() {
    final arms = _arms;
    Map<String, dynamic> at(String text) => {'type': 'number', 'minimum': -1, 'maximum': 1, 'description': 'Metres $text'};
    return ToolDef(
      MotionTools.moveArmTo,
      'Move the tip of the robot\'s arm (between the fingers of its gripper) to a place, measured from the middle of the robot\'s bottom '
          'in the robot\'s own directions; at most ${maxArmStep.toStringAsFixed(1)} m each way from where it is now. '
          'It does not look for obstacles. ${_poseText()}Call it only when the person asked for it.'
          '${_tipNow(arms)}',
      {
        'type': 'object',
        'properties': {
          'forward_m': at('forward of the middle of the robot; negative is behind'),
          'left_m': at('to the robot\'s left; negative is to its right'),
          'up_m': at('above the robot\'s bottom'),
          ..._poseArgs(),
          ..._whichArm(arms),
          ..._photo,
        },
        'required': ['forward_m', 'left_m', 'up_m', if (arms.length > 1) 'arm'],
      },
      _meta,
    );
  }

  String _tipNow(Map<String, ArmShape> arms) {
    final now = [
      for (final a in arms.values)
        if (_armAt(a) case final at?) '${arms.length > 1 ? '${a.name}: ' : ''}${_point(_solver(a).tip(at))}'
    ];
    return now.isEmpty ? '' : ' The tip is now at ${now.join('; ')} from the middle of the robot\'s bottom.';
  }

  ToolDef _armDef() {
    final arms = _arms;
    Map<String, dynamic> way(String text) =>
        {'type': 'number', 'minimum': -maxArmStep, 'maximum': maxArmStep, 'description': 'Metres $text (0.03 = 3 cm)'};
    return ToolDef(
      MotionTools.moveArm,
      'Move the tip of the robot\'s arm (between the fingers of its gripper) by a distance from where it is now. '
          'Directions are the robot\'s own. It does not look for obstacles. ${_poseText()}'
          'Call it only when the person asked for it.'
          '${_tipNow(arms)}',
      {
        'type': 'object',
        'properties': {
          'forward_m': way('forward; negative is backward'),
          'left_m': way('to the robot\'s left; negative is to its right'),
          'up_m': way('up; negative is down'),
          ..._poseArgs(),
          ..._whichArm(arms),
          ..._photo,
        },
        if (arms.length > 1) 'required': ['arm'],
      },
      _meta,
    );
  }

  ToolDef _gripperDef() {
    final arms = _grippers;
    return ToolDef(
      MotionTools.setGripper,
      'Open or close the gripper of the robot\'s arm. It cannot feel whether it holds something.',
      {
        'type': 'object',
        'properties': {
          'open_percent': {
            'type': 'number',
            'minimum': 0,
            'maximum': 100,
            'description': '0 is closed, 100 is fully open. To hold something, close it only to the thing\'s size',
          },
          ..._whichArm(arms),
          ..._photo,
        },
        'required': ['open_percent', if (arms.length > 1) 'arm'],
      },
      _meta,
    );
  }

  static final _moveDef = ToolDef(
    MotionTools.move,
    'Drive the robot straight by a distance, then stop. '
        'It stops early before what a LiDAR or distance sensor sees, if the robot has one; it does not go around. '
        'Call it only when the person asked the robot to move.',
    {
      'type': 'object',
      'properties': {
        'distance_m': {
          'type': 'number',
          'minimum': -maxDistance,
          'maximum': maxDistance,
          'description': 'Metres; positive is forward, negative is backward (0.3 = 30 cm forward)',
        }
      },
      'required': ['distance_m'],
    },
    _meta,
  );

  static final _sideDef = ToolDef(
    MotionTools.moveSideways,
    'Drive the robot sideways by a distance without turning, then stop (only a base with mecanum or omni wheels can). '
        'It stops early before what a LiDAR or distance sensor sees on that side, if the robot has one. '
        'Call it only when the person asked the robot to move.',
    {
      'type': 'object',
      'properties': {
        'distance_m': {
          'type': 'number',
          'minimum': -maxDistance,
          'maximum': maxDistance,
          'description': 'Metres; positive is to the robot\'s left, negative is to its right (0.2 = 20 cm to the left)',
        }
      },
      'required': ['distance_m'],
    },
    _meta,
  );

  static final _turnDef = ToolDef(
    MotionTools.turn,
    'Turn the robot on the spot by an angle, then stop. '
        'It stops early when a LiDAR or distance sensor sees something near enough for the robot\'s corners to hit, if the robot has one. '
        'Call it only when the person asked the robot to move.',
    {
      'type': 'object',
      'properties': {
        'angle_deg': {
          'type': 'number',
          'minimum': -maxTurnDeg,
          'maximum': maxTurnDeg,
          'description': 'Degrees; positive is to the robot\'s left, negative is to its right',
        }
      },
      'required': ['angle_deg'],
    },
    _meta,
  );

  ToolDef _servoDef() {
    final s = _servos;
    String show(String n) {
      final (lo, hi) = (s[n]!.minDeg, s[n]!.maxDeg);
      final now = _angle(n);
      return '$n: ${lo.round()} to ${hi.round()}${now == null ? '' : ' (now ${now.round()})'}';
    }

    return ToolDef(
      MotionTools.moveServo,
      'Turn one of the robot\'s servos (its hands, neck or arm) to an angle. '
          'Angles in degrees: ${s.keys.map(show).join(', ')}.',
      {
        'type': 'object',
        'properties': {
          'joint': {'type': 'string', 'description': 'The servo\'s name', if (s.isNotEmpty) 'enum': s.keys.toList()},
          'angle_deg': {'type': 'number', 'description': 'The angle to turn it to'},
        },
        'required': ['joint', 'angle_deg'],
      },
      _meta,
    );
  }

  ToolDef _spinDef() {
    final s = _spinners;
    return ToolDef(
      MotionTools.spinJoint,
      'Turn one of the robot\'s joints that turn round and round (a turntable, a wheel of a tool) for a while, then stop it. '
          'It has no position: only how fast and how long. Call it only when the person asked for it.',
      {
        'type': 'object',
        'properties': {
          'joint': {'type': 'string', 'description': 'The joint\'s name', if (s.isNotEmpty) 'enum': s.keys.toList()},
          'speed_percent': {
            'type': 'number',
            'minimum': -100,
            'maximum': 100,
            'description': 'How fast, of its top speed; negative turns the other way',
          },
          'seconds': {'type': 'number', 'minimum': 0, 'maximum': maxSpinSeconds, 'description': 'How long'},
        },
        'required': ['joint', 'speed_percent', 'seconds'],
      },
      _meta,
    );
  }

  /// Turn [joint] at [percent] of its top speed for [seconds], sending the
  /// command every [tick] (the device stops it when they stop coming).
  Future<ToolResult> _spin(String joint, double percent, double seconds) async {
    if (!servosOn) return ToolResult.rejected(ToolReason.servosOff);
    final spec = _spinners[joint];
    if (spec == null) return ToolResult.rejected('${ToolReason.invalidArgs}: no joint $joint that turns by its speed');
    final top = spec.maxSpeed ?? 2 * math.pi;
    final speed = top * percent.clamp(-100, 100) / 100;
    final end = _clock.elapsed + Duration(microseconds: (seconds.clamp(0, maxSpinSeconds) * 1e6).round());
    try {
      while (_clock.elapsed < end) {
        if (_abort case final why?) {
          return ToolResult('aborted', reason: why, content: '${ToolReason.explain('aborted', why)}; $joint stopped');
        }
        send(frames.jointCommand(joint, speed));
        await Future<void>.delayed(tick);
      }
    } finally {
      send(frames.jointCommand(joint, 0));
    }
    return ToolResult.ok('$joint turned for ${seconds.toStringAsFixed(1)} s at ${percent.round()} % of its top speed, then stopped '
        '(nothing measured it)');
  }

  // ── running ─────────────────────────────────────────────────────────────
  /// End the motion running now: the stop goes out at once.
  void abort(String reason) {
    if (_running == null || _abort != null) return;
    _abort = reason;
    if (driving) send(frames.stopFrame());
  }

  Future<ToolResult> run(String name, Map<String, dynamic> args) async {
    if (_running != null) return ToolResult.rejected(ToolReason.alreadyMoving);
    double arg(String k) => (args[k] as num).toDouble();
    _running = name;
    _abort = null;
    try {
      switch (name) {
        case MotionTools.move:
          return await _drive(arg('distance_m'), turn: false);
        case MotionTools.moveSideways:
          if (!movesSideways) return ToolResult.rejected('${ToolReason.invalidArgs}: this robot does not move sideways');
          return await _drive(arg('distance_m'), turn: false, side: true);
        case MotionTools.turn:
          if (!turnsOnSpot) {
            return ToolResult.rejected('${ToolReason.invalidArgs}: this robot cannot turn on the spot (it turns like a car)');
          }
          return await _drive(arg('angle_deg') * math.pi / 180, turn: true);
        case MotionTools.spinJoint:
          return await _spin(args['joint'] as String, arg('speed_percent'), arg('seconds'));
        case MotionTools.moveServo:
          return await _servo(args['joint'] as String, arg('angle_deg'));
        case MotionTools.moveArm:
        case MotionTools.moveArmTo:
          double by(String k) => (args[k] as num? ?? 0).toDouble();
          return await _moveArm(args['arm'] as String?, (by('forward_m'), by('left_m'), by('up_m')),
              to: name == MotionTools.moveArmTo, point: args['point'] as String?, twistDeg: (args['twist_deg'] as num?)?.toDouble());
        case MotionTools.setGripper:
          return await _setGripper(args['arm'] as String?, arg('open_percent'));
      }
      return ToolResult.rejected(ToolReason.unknownTool);
    } finally {
      _running = null;
      _abort = null;
    }
  }

  Future<ToolResult> _drive(double target, {required bool turn, bool side = false}) async {
    final mode = driveMode;
    if (mode == null) return ToolResult.rejected(ToolReason.noRobot);
    if (mode == 'off') return ToolResult.rejected(ToolReason.driveOff);
    final measured = mode == 'encoder';
    final top = turn
        ? math.min(maxAngular, _robot?.maxAngular ?? maxAngular)
        : math.min(maxLinear, (side ? _robot?.maxLateral : _robot?.maxLinear) ?? maxLinear);
    if (top <= 0) return ToolResult.rejected(ToolReason.driveOff);
    final slowest = math.min(top, turn ? _minAngular : _minLinear);
    final goal = target.abs(), sign = target < 0 ? -1.0 : 1.0;
    final close = turn ? 0.02 : 0.005; // rad, m
    final step = turn ? 0.03 : 0.005; // less than this is standing still

    _forward = _side = _turned = 0;
    final start = _clock.elapsed;
    _lastOdom = start;
    final planned = Duration(microseconds: (goal / top * 1e6).round());
    var best = 0.0;
    var bestAt = start;
    // without encoders: the speeds told so far, times how long each lasted
    var told = 0.0, speed = 0.0;
    var toldAt = start;
    // the sensors that looked ahead on the way: one that falls silent ends it
    final watching = <String>{};

    double done() => measured
        ? (turn ? _turned : (side ? _side : _forward)) * sign
        : math.min(goal, told);
    String how() {
      final d = done() * sign;
      final amount = turn
          ? 'turned ${(d * 180 / math.pi).round()} degrees'
          : side
              ? 'moved ${d.abs().toStringAsFixed(2)} m to the ${d < 0 ? 'right' : 'left'}'
              : 'moved ${d.toStringAsFixed(2)} m';
      return measured ? '$amount (measured by the ${_robot?.wheelSeparation == null ? 'robot' : 'wheels'})' : 'about: $amount (from the time; nothing measured it)';
    }

    ToolResult stopped(String reason) {
      send(frames.stopFrame());
      return ToolResult('aborted', reason: reason, content: '${ToolReason.explain('aborted', reason)}; ${how()}');
    }

    while (true) {
      final abort = _abort;
      if (abort != null) return stopped(abort);
      final now = _clock.elapsed;
      told += speed * (now - toldAt).inMicroseconds / 1e6;
      toldAt = now;
      final left = goal - done();
      if (left <= (measured ? close : 0)) break;
      if (measured) {
        if (done() > best + step) {
          best = done();
          bestAt = now;
        }
        if (now - _lastOdom > stallAfter) return stopped(ToolReason.noWheelFeedback);
        if (now - bestAt > stallAfter) return stopped(ToolReason.wheelsNotTurning);
        if (now - start > planned * 3 + const Duration(seconds: 5)) return stopped(ToolReason.timeout);
      }
      // slow down near the end, so it does not run past
      speed = measured ? (left * (turn ? 2.0 : 1.5)).clamp(slowest, top).toDouble() : top;
      final body = _robot?.size ?? BodySize.smabo;
      final toward = side ? (target > 0 ? Toward.left : Toward.right) : (target > 0 ? Toward.forward : Toward.back);
      final way = turn ? _obstacles.lookAround(body: body) : _obstacles.lookToward(toward, body: body);
      if (watching.difference(way.by).isNotEmpty) return stopped(ToolReason.sensorSilent);
      watching.addAll(way.by);
      if (way.room case final room?) {
        if (room <= (turn ? turnRoom : keepRoom)) {
          final r = stopped(ToolReason.obstacle);
          return ToolResult(r.status,
              reason: r.reason,
              content: '${r.content}; ${turn ? '${room.toStringAsFixed(2)} m between what its corners sweep and the nearest thing' : '${math.max(0, room).toStringAsFixed(2)} m of room ${switch (toward) { Toward.forward => 'in front', Toward.back => 'behind', Toward.left => 'on the left', Toward.right => 'on the right' }}'}'
                  ' (seen by ${way.nearest})');
        }
        if (!turn) speed = math.min(speed, math.max(slowest, (room - keepRoom) * 1.5));
      }
      send(turn
          ? frames.twist(0, speed * sign)
          : side
              ? frames.twist(0, 0, side: speed * sign)
              : frames.twist(speed * sign, 0));
      await Future<void>.delayed(tick);
    }
    send(frames.stopFrame());
    return ToolResult.ok(watching.isNotEmpty ? how() : '${how()}; no sensor looked for obstacles');
  }

  Future<ToolResult> _servo(String joint, double target) async {
    if (!servosOn) return ToolResult.rejected(ToolReason.servosOff);
    final spec = _servos[joint];
    if (spec == null) return ToolResult.rejected('${ToolReason.invalidArgs}: no servo $joint');
    final (lo, hi) = (spec.minDeg, spec.maxDeg);
    if (target < lo || target > hi) {
      return ToolResult.rejected('${ToolReason.invalidArgs}: $joint turns from ${lo.round()} to ${hi.round()} degrees');
    }
    var now = _angle(joint) ?? target;
    final step = servoSpeedDeg * tick.inMicroseconds / 1e6;
    while (true) {
      final abort = _abort;
      if (abort != null) {
        final at = spec.readsPosition ? _angle(joint) ?? now : now;
        return ToolResult('aborted',
            reason: abort, content: '${ToolReason.explain('aborted', abort)}; $joint is at ${at.round()} degrees');
      }
      final left = target - now;
      now = left.abs() <= step ? target : now + step * left.sign;
      send(frames.servo(joint, now * math.pi / 180));
      if (!spec.readsPosition) _joints[joint] = now;
      if (now == target) break;
      await Future<void>.delayed(tick);
    }
    if (spec.readsPosition) return _arrived(joint, target);
    return ToolResult.ok('$joint was told to go to ${target.round()} degrees (servos do not report where they are)');
  }

  /// The tip by [v] from where it is, or to [v] ([to]); pointing [point], twisted by [twistDeg].
  Future<ToolResult> _moveArm(String? name, Vec v, {bool to = false, String? point, double? twistDeg}) async {
    if (!servosOn) return ToolResult.rejected(ToolReason.servosOff);
    final arm = name == null ? _arms.values.firstOrNull : _arms[name];
    if (arm == null) return ToolResult.rejected(ToolReason.noArm);
    final n = arm.joints.length;
    if (point != null && !ArmSolver.canPoint(n)) {
      return ToolResult.rejected('${ToolReason.invalidArgs}: this arm has $n joints; it cannot choose which way the gripper points');
    }
    if (twistDeg != null && !ArmSolver.canTwist(n)) {
      return ToolResult.rejected('${ToolReason.invalidArgs}: this arm has $n joints; it cannot twist the gripper');
    }
    final from = _armAt(arm);
    if (from == null) return ToolResult.rejected(ToolReason.armUnknown);
    final solver = _solver(arm);
    final was = solver.tip(from);
    final target = to ? v : (was.$1 + v.$1, was.$2 + v.$2, was.$3 + v.$3);
    final by = (target.$1 - was.$1, target.$2 - was.$2, target.$3 - was.$3);
    if (to && [by.$1, by.$2, by.$3].any((d) => d.abs() > maxArmStep + 1e-9)) {
      return ToolResult.rejected('${ToolReason.invalidArgs}: at most ${maxArmStep.toStringAsFixed(1)} m each way from where the tip is now '
          '(${_point(was)})');
    }
    if (!to && by == (0.0, 0.0, 0.0) && point == null && twistDeg == null) {
      return ToolResult.rejected('${ToolReason.invalidArgs}: say how far to move');
    }
    final plan = solver.planPose(from, target,
        point: point == null ? null : pointings[point], twist: twistDeg == null ? null : twistDeg * math.pi / 180);
    if (plan.hitsBody) return ToolResult.rejected(ToolReason.armHitsBody);
    if (plan.cannotPoint) {
      final off = plan.pointOffDeg;
      return ToolResult('rejected',
          reason: ToolReason.armCannotPoint,
          content: '${ToolReason.explain('rejected', ToolReason.armCannotPoint)}; it did not move. '
              '${off == null ? 'Try another place, or let it point any way' : 'The closest it gets there is ${off.round()} degrees away'}');
    }
    if (plan.nearest case final p?) {
      return ToolResult('rejected',
          reason: ToolReason.armOutOfReach,
          content: '${ToolReason.explain('rejected', ToolReason.armOutOfReach)}; it did not move. The nearest it can get is '
              '${to ? _point(p) : '${_way((p.$1 - was.$1, p.$2 - was.$2, p.$3 - was.$3))} from where it is now'}');
    }
    return _follow(plan.path, () {
      final at = _armAt(arm);
      if (at == null) return 'it is not known where the tip is';
      final pose = solver.pose(at);
      final p = pose.at;
      return 'the tip moved ${_way((p.$1 - was.$1, p.$2 - was.$2, p.$3 - was.$3))}; it is now at ${_point(p)}'
          '${point == null ? '' : ', pointing $point'}'
          '${plan.straight ? '' : ' (it swung there, not along a straight line)'}';
    }, tip: solver.tip);
  }

  static String _way(Vec d) => '${_signed(d.$1)} m forward, ${_signed(d.$2)} m left, ${_signed(d.$3)} m up';
  static String _signed(double v) {
    final s = v.toStringAsFixed(3);
    return s == '-0.000' ? '0.000' : s;
  }

  Future<ToolResult> _setGripper(String? name, double percent) async {
    if (!servosOn) return ToolResult.rejected(ToolReason.servosOff);
    final arm = name == null ? _grippers.values.firstOrNull : _grippers[name];
    if (arm == null) return ToolResult.rejected(ToolReason.noArm);
    final g = arm.gripper!, j = _powered[g.joint]!;
    final to = (g.closed + (g.open - g.closed) * percent / 100).clamp(j.min, j.max).toDouble();
    return _follow([
      {g.joint: to}
    ], () => 'the gripper is ${_openPercent(arm)?.round() ?? '?'}% open');
  }

  /// The joints through [path], one after another, each within its speed limit.
  /// [tip]: where the tip is with the joints so, to limit its speed too.
  Future<ToolResult> _follow(List<Map<String, double>> path, String Function() how,
      {Vec Function(Map<String, double>)? tip}) async {
    final on = _powered;
    final goal = path.last;
    final dt = tick.inMicroseconds / 1e6;
    final reads = goal.keys.every((n) => on[n]!.readsPosition);
    double speed(Joint j) => math.min(j.revolute ? servoSpeedDeg * math.pi / 180 : _slideSpeed, j.maxSpeed ?? double.infinity);
    late Map<String, double> now;
    // /joint_states of a joint that does not read its position is what it was told a moment ago
    void keepTold() {
      for (final e in now.entries) {
        if (!on[e.key]!.readsPosition) _joints[e.key] = e.value * 180 / math.pi;
      }
    }

    String told() {
      keepTold();
      return reads ? how() : '${how()} (as told; the servos do not report where they are)';
    }

    ToolResult aborted(String why) =>
        ToolResult('aborted', reason: why, content: '${ToolReason.explain('aborted', why)}; ${told()}');

    now = {for (final n in goal.keys) n: _at(on[n]!) ?? goal[n]!};
    for (final next in path) {
      var seconds = 0.0;
      for (final n in next.keys) {
        seconds = math.max(seconds, (next[n]! - now[n]!).abs() / speed(on[n]!));
      }
      if (tip != null) {
        final (a, b) = (tip(now), tip(next));
        final far = math.sqrt(math.pow(a.$1 - b.$1, 2) + math.pow(a.$2 - b.$2, 2) + math.pow(a.$3 - b.$3, 2));
        seconds = math.max(seconds, far / armSpeed);
      }
      final ticks = math.max(1, (seconds / dt).ceil());
      final start = now;
      for (var k = 1; k <= ticks; k++) {
        if (_abort case final why?) return aborted(why);
        now = {for (final n in next.keys) n: start[n]! + (next[n]! - start[n]!) * k / ticks};
        send(frames.servos(now));
        keepTold();
        await Future<void>.delayed(tick);
      }
    }
    // Joints that say where they are: wait until they got there, or no longer come closer.
    bool there() => goal.entries.every((e) {
          final j = on[e.key]!;
          return !j.readsPosition || ((_at(j) ?? e.value) - e.value).abs() <= (j.revolute ? 0.035 : 0.002);
        });
    final since = _clock.elapsed;
    while (!there() && _clock.elapsed - since < stallAfter && _abort == null) {
      await Future<void>.delayed(tick);
    }
    if (_abort case final why?) return aborted(why);
    return there() ? ToolResult.ok(told()) : aborted(ToolReason.jointNotThere);
  }

  /// For a joint that says where it is: waits until it got there (or no longer
  /// comes closer), and tells where it really is.
  Future<ToolResult> _arrived(String joint, double target) async {
    const near = 2.0; // deg
    final since = _clock.elapsed;
    while (((_joints[joint] ?? target) - target).abs() > near && _clock.elapsed - since < stallAfter && _abort == null) {
      await Future<void>.delayed(tick);
    }
    final at = _joints[joint];
    if (at == null) return ToolResult.ok('$joint was told to go to ${target.round()} degrees (it has not said where it is)');
    if ((at - target).abs() <= near) return ToolResult.ok('$joint is at ${at.round()} degrees');
    final why = _abort ?? ToolReason.jointNotThere;
    return ToolResult('aborted',
        reason: why, content: '${ToolReason.explain('aborted', why)}; $joint is at ${at.round()} degrees');
  }
}
