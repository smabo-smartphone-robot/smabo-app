/// The tool layer (Tool Executor): the one place every tool call goes
/// through, whether it comes from the server's own conversation host (agent.dart)
/// or from a host outside through the MCP server (mcp.dart).
///
///   * the list: smabo's own tools (say, set_expression, get_status, look, the
///     reading ones of senses.dart, the moving ones of motion.dart and stop)
///     and the tools extensions registered on `/tools/list`
///   * a call: is the tool there → do the arguments fit its schema → may it
///     move the robot → run → wait for the result with the same id → log →
///     return it
///   * a tool that moves the robot runs only when [permissions] allow motion,
///     nobody drives from a browser, and no other moving tool runs;
///     [ToolExecutor.stopMoves] ends it (an extension gets `/tools/cancel`)
///   * `look` and `get_detections` use the camera, and `get_location` the GPS,
///     only when the settings allow it. `look` takes a photo with any camera in
///     `/cameras` (the phone's when none is named)
///   * while the emergency stop is on (emergency_stop.dart), no moving tool runs
///   * an extension's tools go away when it disconnects; its calls still
///     running end as aborted
///
/// It knows nothing about LLMs.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../frames.dart' as frames;
import '../obstacles.dart';
import 'motion.dart';
import 'permissions.dart';
import 'schema.dart';
import 'senses.dart';

/// A tool, in the shape of an MCP tool definition. smabo's own fields are in
/// [meta] (`_meta`): `smabo/moves` (moves the robot; a tool that does not say
/// is taken as moving) and `smabo/timeout_s` (how long to wait for the result).
class ToolDef {
  ToolDef(this.name, this.description, this.inputSchema, [Map<String, dynamic>? meta]) : meta = meta ?? {};
  final String name;
  final String description;
  final Map<String, dynamic> inputSchema;
  final Map<String, dynamic> meta;

  bool get moves => meta['smabo/moves'] != false;

  Duration get timeout {
    final s = meta['smabo/timeout_s'];
    return Duration(milliseconds: ((s is num && s > 0 ? s : 30) * 1000).round());
  }

  /// The MCP shape (with `_meta`).
  Map<String, dynamic> toJson() =>
      {'name': name, 'description': description, 'inputSchema': inputSchema, if (meta.isNotEmpty) '_meta': meta};

  static final _namePattern = RegExp(r'^[A-Za-z0-9_.-]{1,64}$');

  /// A definition an extension sent (smabo_interfaces/Tool), or why it is not one.
  static (ToolDef?, String?) parse(Object? j) {
    if (j is! Map) return (null, 'not an object');
    final name = j['name'];
    if (name is! String || !_namePattern.hasMatch(name)) return (null, 'name must be 1-64 letters, digits, _ . -');
    final description = j['description'];
    if (description is! String || description.trim().isEmpty) return (null, 'description is missing');
    final text = j['input_schema'] ?? '';
    Object? schema;
    try {
      if (text is String) schema = text.trim().isEmpty ? {'type': 'object', 'properties': {}} : jsonDecode(text);
    } on FormatException {
      schema = null;
    }
    if (schema is! Map || schema['type'] != 'object') return (null, 'input_schema must be the JSON text of an object schema');
    final moves = j['moves'] ?? true, timeout = j['timeout_s'] ?? 0;
    if (moves is! bool) return (null, 'moves must be true or false');
    if (timeout is! num) return (null, 'timeout_s must be a number');
    return (
      ToolDef(name, description, schema.cast<String, dynamic>(),
          {'smabo/moves': moves, if (timeout > 0) 'smabo/timeout_s': timeout}),
      null
    );
  }
}

/// A picture a tool gives back ([data]: base64).
class ToolImage {
  ToolImage(this.mime, this.data);
  final String mime;
  final String data;
}

/// How a call ended. [status] follows the commands with a result
/// (succeeded, aborted, rejected); [content] is the text given back to the LLM.
class ToolResult {
  ToolResult(this.status, {this.reason, this.content, this.image});
  ToolResult.ok([String? content]) : this('succeeded', content: content);
  ToolResult.rejected(String reason) : this('rejected', reason: reason);
  ToolResult.aborted(String reason) : this('aborted', reason: reason);

  final String status;
  final String? reason;
  final String? content;
  final ToolImage? image;

  bool get ok => status == 'succeeded';

  /// What the LLM (or a host outside) reads.
  String get text => content ?? (ok ? 'done' : ToolReason.explain(status, reason));

  Map<String, dynamic> toJson() =>
      {'status': status, if (reason != null) 'reason': reason, if (content != null) 'content': content};
}

/// Why a call is turned down.
class ToolReason {
  static const unknownTool = 'unknown_tool';
  static const invalidArgs = 'invalid_args';
  static const movesNotAllowed = 'moving_tools_not_enabled';
  static const cameraNotAllowed = 'camera_not_allowed';
  static const nobodyThere = 'nothing_connected_can_do_it';
  static const extensionDisconnected = 'extension_disconnected';
  static const timeout = 'timeout';
  static const visionOff = 'image_processing_is_off';
  static const nothingFromCamera = 'no_recent_picture';
  static const nothingFromLidar = 'lidar_is_silent';
  static const locationNotAllowed = 'location_not_allowed';
  static const nothingFromImu = 'motion_sensor_is_silent';
  static const nothingFromGps = 'no_recent_gps_fix';

  // moving tools
  static const drivenFromBrowser = 'driven_from_browser';
  static const alreadyMoving = 'already_moving';
  static const noRobot = 'robot_not_connected';
  static const driveOff = 'drive_is_off';
  static const servosOff = 'servos_are_off';
  static const stopped = 'stopped';
  static const otherDriver = 'another_program_drives';
  static const turnedOff = 'turned_off';
  static const wheelsNotTurning = 'wheels_not_turning';
  static const noWheelFeedback = 'no_wheel_feedback';
  static const obstacle = 'obstacle';
  static const sensorSilent = 'distance_sensor_went_silent';
  static const jointNotThere = 'joint_did_not_get_there';
  static const emergencyStop = 'emergency_stop';
  static const noArm = 'no_arm';
  static const armUnknown = 'arm_position_unknown';
  static const armOutOfReach = 'out_of_reach';
  static const armHitsBody = 'arm_would_hit_the_robot';
  static const armCannotPoint = 'cannot_point_that_way';

  static const _meaning = {
    movesNotAllowed: 'the settings do not allow tools to move the robot',
    cameraNotAllowed: 'the settings do not allow tools to see the camera',
    'camera_off': 'the camera is turned off on the phone',
    visionOff: 'a person turns it on, and chooses what it looks for, on the Vision screen',
    nothingFromCamera: 'the image processing has sent nothing lately; the camera may be turned off on the phone',
    nothingFromLidar: 'nothing has come from the LiDAR or a distance sensor lately',
    locationNotAllowed: 'the settings do not allow tools to know where the robot is',
    nothingFromImu: 'nothing usable has come from the phone\'s motion sensor lately; it may be turned off on the phone',
    nothingFromGps: 'the phone has not told its position lately; the GPS may be turned off on the phone, or it is indoors',
    nobodyThere: 'what does this (the phone app) is not connected',
    drivenFromBrowser: 'someone is driving the robot from a browser',
    alreadyMoving: 'the robot is already moving',
    noRobot: 'the device that drives the motors is not connected',
    driveOff: 'the drive is turned off in the settings',
    servosOff: 'the servos are turned off in the settings',
    stopped: 'a person asked the robot to stop; do not move again unless asked',
    otherDriver: 'another program (the phone\'s tracking, or one outside) is driving the robot',
    wheelsNotTurning: 'the wheels do not turn',
    noWheelFeedback: 'nothing tells how the robot moves (the wheel encoders or its odometry are silent)',
    obstacle: 'something is in the way; it does not go around it',
    sensorSilent: 'the sensor that looked for obstacles stopped sending',
    jointNotThere: 'the joint stopped before the angle it was told to go to',
    emergencyStop: 'the emergency stop is on; nothing moves until a person releases it',
    noArm: 'the robot has no such arm, its servos are turned off, or the shape of the arm is not known',
    armUnknown: 'nothing has told where the arm\'s joints are',
    armOutOfReach: 'the tip of the arm cannot get there',
    armHitsBody: 'the arm would go into the robot\'s own body on the way; it did not move',
    armCannotPoint: 'the tip can get there, but not pointing that way',
  };

  /// What the LLM reads when a call did not succeed.
  static String explain(String status, String? reason) {
    if (reason == null) return status;
    final m = _meaning[reason];
    return '$status: $reason${m == null ? '' : ' ($m)'}';
  }
}

/// What the tool layer needs from the server.
abstract class ToolHost {
  /// Hand [frame], a publish of [topic], to whoever asked for it.
  void send(String topic, String frame);

  /// Whether something connected takes [command] and answers it (on `<command>/result`).
  bool answers(String command);

  /// The REST address of what takes [command], or null.
  String? urlOf(String command);

  /// A summary for `get_status`.
  Future<Map<String, dynamic>> status();

  /// Something connected said it is the robot, or a part of it.
  bool get robotConnected;

  /// Whether someone has control in a browser (control.dart).
  bool get drivenFromBrowser;

  /// The emergency stop is on (emergency_stop.dart).
  bool get emergencyStopped;
  void log(String message);
}

class _Pending {
  _Pending(this.name, this.owner, [this.cancel]);
  final String name;

  /// The extension that runs it (null for smabo's own tools).
  final Object? owner;

  /// Tell the extension to end it (`/tools/cancel`).
  final void Function(String reason)? cancel;
  bool moves = false;
  final completer = Completer<ToolResult>();
}

/// smabo's own tools.
class BuiltinTools {
  static const say = 'say';
  static const setExpression = 'set_expression';
  static const getStatus = 'get_status';
  static const look = 'look';
  static const stop = 'stop';

  static const names = {
    say, setExpression, getStatus, look, stop, //
    ...SenseTools.all,
    ...MotionTools.all,
  };
}

class ToolExecutor {
  ToolExecutor(this.host);
  final ToolHost host;

  /// What the tools may do, whoever calls them (all off at first).
  final permissions = ToolPermissions();

  /// What stands in the robot's way, from its distance sensors.
  final Obstacles obstacles = Obstacles();

  /// smabo's own moving tools.
  late final Motion motion = Motion(send: (frame) => host.send((jsonDecode(frame) as Map)['topic'] as String, frame), obstacles: obstacles);

  /// What the camera, the LiDAR and the phone's sensors tell.
  late final Senses senses = Senses(obstacles: obstacles);

  /// The names of the robot's cameras (`/cameras`); empty: only the phone's, if it is there.
  List<String> cameras = const [];

  /// The moving tool running now (smabo's own or an extension's), or null.
  String? get moving => _moving;
  String? _moving;

  /// Who called [moving] (agent, mcp), or null.
  String? get movingFor => _moving == null ? null : _movingFor;
  String? _movingFor;

  /// How many times [stopMoves] was called: a conversation that was moving the
  /// robot notices it and ends, instead of trying again.
  int get stops => _stops;
  int _stops = 0;

  /// Called when the list changes (an extension registered or left).
  void Function()? onToolsChanged;

  /// name → (definition, the extension that registered it, how to send to it)
  final Map<String, (ToolDef, Object, void Function(String))> _registered = {};
  final Map<String, _Pending> _pending = {};
  int _seq = 0;
  List<String> _expressionNames = [];
  final HttpClient _http = HttpClient()..connectionTimeout = const Duration(seconds: 2);

  void close() => _http.close(force: true);

  // ── the list ────────────────────────────────────────────────────────────
  ToolDef _sayDef() => ToolDef(
        BuiltinTools.say,
        'Say something aloud with the robot\'s voice (and show it as a speech bubble on its face).',
        {
          'type': 'object',
          'properties': {
            'text': {'type': 'string', 'description': 'What to say'}
          },
          'required': ['text'],
        },
        {'smabo/moves': false, 'smabo/timeout_s': 120},
      );

  ToolDef _expressionDef() => ToolDef(
        BuiltinTools.setExpression,
        'Change the robot\'s facial expression (shown on the phone that is its face).',
        {
          'type': 'object',
          'properties': {
            'name': {
              'type': 'string',
              'description': 'The expression\'s name',
              if (_expressionNames.isNotEmpty) 'enum': _expressionNames,
            }
          },
          'required': ['name'],
        },
        {'smabo/moves': false, 'smabo/timeout_s': 5},
      );

  ToolDef _statusDef() => ToolDef(
        BuiltinTools.getStatus,
        'Read the robot\'s state: what is connected (the phone app, the device that drives '
            'the motors, other programs), whether someone is driving it from a '
            'browser, which parts answer (the servo driver, the LiDAR and other distance sensors, the wheel encoders), the '
            'servos\' angles, and where odometry puts it.',
        {'type': 'object', 'properties': {}},
        {'smabo/moves': false, 'smabo/timeout_s': 5},
      );

  /// The camera `look` takes when none is named: the phone's (null: whoever
  /// answers an unnamed request, smabo-app), or the first when there is no phone.
  String? _defaultCamera() => cameras.isEmpty || cameras.contains('phone') ? null : cameras.first;

  ToolDef _lookDef() => ToolDef(
        BuiltinTools.look,
        'Take a photo with the robot\'s camera (the phone that is its face${cameras.length > 1 ? ', or another one' : ''}) and look at it. '
            'Use it when you need to see what is in front of the robot.',
        {
          'type': 'object',
          'properties': {
            if (cameras.length > 1)
              'camera': {
                'type': 'string',
                'enum': cameras,
                'description': 'Which camera (get_status tells where each is); left out: the phone\'s (or the first, without a phone)',
              }
          },
        },
        {'smabo/moves': false, 'smabo/timeout_s': 10},
      );

  static final _stopDef = ToolDef(
    BuiltinTools.stop,
    'Stop the robot at once, whatever it is doing.',
    {'type': 'object', 'properties': {}},
    {'smabo/moves': false, 'smabo/timeout_s': 1},
  );

  /// Every tool there is, also those that may not be called now.
  List<ToolDef> all() => [
        _sayDef(), _expressionDef(), _statusDef(), _lookDef(), _stopDef, //
        Senses.detectionsDef, Senses.distancesDef, Senses.postureDef, Senses.locationDef,
        ...motion.all, for (final r in _registered.values) r.$1
      ];

  /// The tools that may be called now: moving ones only when the settings
  /// allow motion and the robot has the parts. Reads the expression names from
  /// smabo-app first.
  Future<List<ToolDef>> list() async {
    await _refreshExpressionNames();
    final registered = [for (final r in _registered.values) r.$1];
    final moves = [
      if (permissions.allowMotion) ...[
        if (host.robotConnected) ...motion.usable,
        for (final t in registered) if (t.moves) t,
      ]
    ];
    return [
      _sayDef(), _expressionDef(), _statusDef(), //
      if (permissions.allowCamera && host.answers('/camera/snapshot')) _lookDef(),
      if (permissions.allowCamera && senses.visionOn) Senses.detectionsDef,
      if (senses.hasScan || obstacles.hasRanges) Senses.distancesDef,
      if (senses.hasImu) Senses.postureDef,
      if (permissions.allowLocation && senses.hasFix) Senses.locationDef,
      for (final t in registered) if (!t.moves) t,
      ...moves,
      if (moves.isNotEmpty) _stopDef,
    ];
  }

  Future<void> _refreshExpressionNames() async {
    final url = host.urlOf('/robot_face/expression');
    if (url == null) return;
    try {
      final req = await _http.getUrl(Uri.parse('$url/face/expressions')).timeout(const Duration(seconds: 2));
      final res = await req.close().timeout(const Duration(seconds: 2));
      final body = await utf8.decodeStream(res).timeout(const Duration(seconds: 2));
      if (res.statusCode != 200) return;
      final j = jsonDecode(body);
      final list = j is Map ? j['expressions'] : null;
      if (list is! List) return;
      final names = [
        for (final e in list)
          if (e is Map && e['name'] is String && (e['name'] as String).isNotEmpty) e['name'] as String
      ];
      if (names.isNotEmpty) _expressionNames = names;
    } catch (_) {
      // keep the names read before
    }
  }

  ToolDef? _find(String name) {
    for (final t in all()) {
      if (t.name == name) return t;
    }
    return null;
  }

  // ── a call ──────────────────────────────────────────────────────────────
  /// Run [name] with [args]. [caller]: agent (the conversation host) or mcp.
  Future<ToolResult> call(String name, Map<String, dynamic> args, {required String caller}) async {
    final r = await _call(name, args, caller);
    host.log('tool: $caller → $name ${_short(jsonEncode(args))} → ${r.status}'
        '${r.reason == null ? '' : ' (${r.reason})'}');
    return r;
  }

  Future<ToolResult> _call(String name, Map<String, dynamic> args, String caller) async {
    final def = _find(name);
    if (def == null) return ToolResult.rejected(ToolReason.unknownTool);
    final err = schemaError(args, def.inputSchema);
    if (err != null) return ToolResult.rejected('${ToolReason.invalidArgs}: $err');
    if (def.moves) {
      if (!permissions.allowMotion) return ToolResult.rejected(ToolReason.movesNotAllowed);
      if (host.emergencyStopped) return ToolResult.rejected(ToolReason.emergencyStop);
      if (host.drivenFromBrowser) return ToolResult.rejected(ToolReason.drivenFromBrowser);
      if (_moving != null) return ToolResult.rejected(ToolReason.alreadyMoving);
      _moving = name;
      _movingFor = caller;
      host.log('tool: $caller moves the robot: $name ${_short(jsonEncode(args))}');
      try {
        if (_registered.containsKey(name)) return await _extension(def, args);
        if (!host.robotConnected) return ToolResult.rejected(ToolReason.noRobot);
        final r = await motion.run(name, args);
        return args['photo'] == true && r.status != 'rejected' ? await _withPhoto(r) : r;
      } finally {
        _moving = null;
      }
    }
    switch (name) {
      case BuiltinTools.getStatus:
        return ToolResult.ok(jsonEncode(await host.status()));
      case BuiltinTools.stop:
        // the conversation itself may stop and go on; anyone else ends it
        stopMoves(ToolReason.stopped, countIt: caller != 'agent');
        return ToolResult.ok('stopped');
      case BuiltinTools.look:
        if (!permissions.allowCamera) return ToolResult.rejected(ToolReason.cameraNotAllowed);
        final camera = args['camera'] is String ? args['camera'] as String : _defaultCamera();
        return _command(def, '/camera/snapshot', {if (camera != null) 'camera': camera});
      case SenseTools.findings:
        if (!permissions.allowCamera) return ToolResult.rejected(ToolReason.cameraNotAllowed);
        return senses.detections();
      case SenseTools.distances:
        return senses.distances();
      case SenseTools.posture:
        return senses.posture();
      case SenseTools.location:
        if (!permissions.allowLocation) return ToolResult.rejected(ToolReason.locationNotAllowed);
        return senses.location();
      case BuiltinTools.say:
        return _command(def, '/speech/say', {'text': args['text']});
      case BuiltinTools.setExpression:
        return _command(def, '/robot_face/expression', {'name': args['name']});
    }
    return _extension(def, args);
  }

  /// [r] of a motion, with a photo taken after it (or why there is none).
  Future<ToolResult> _withPhoto(ToolResult r) async {
    final ToolResult p;
    if (!permissions.allowCamera) {
      p = ToolResult.rejected(ToolReason.cameraNotAllowed);
    } else {
      await Future<void>.delayed(const Duration(milliseconds: 300)); // until it stands still
      p = await _command(_lookDef(), '/camera/snapshot', const {});
    }
    return ToolResult(r.status,
        reason: r.reason,
        content: p.image == null ? '${r.text}. No photo: ${p.text}' : '${r.text}. ${p.text}',
        image: p.image);
  }

  Future<ToolResult> _extension(ToolDef def, Map<String, dynamic> args) async {
    final (_, owner, send) = _registered[def.name]!;
    final id = 'server-${++_seq}';
    final p = _Pending(
        def.name,
        owner,
        (reason) => send(frames.pub('/tools/cancel', {'id': id, 'reason': reason})))
      ..moves = def.moves;
    _pending[id] = p;
    send(frames.pub('/tools/call', {'id': id, 'name': def.name, 'args': jsonEncode(args)}));
    return _wait(id, p, def.timeout);
  }

  /// End what moves the robot now, and stop it. [countIt]: see [stops].
  void stopMoves(String reason, {bool countIt = true}) {
    if (countIt) _stops++;
    motion.abort(reason);
    for (final e in _pending.entries.toList()) {
      if (!e.value.moves) continue;
      e.value.cancel?.call(reason);
      _finish(e.key, ToolResult.aborted(reason));
    }
    if (host.robotConnected) host.send('/cmd_vel', frames.stopFrame());
  }

  /// A command with a result (protocol.json `commands`).
  Future<ToolResult> _command(ToolDef def, String topic, Map<String, dynamic> args) async {
    if (!host.answers(topic)) return ToolResult.rejected(ToolReason.nobodyThere);
    final id = 'server-${++_seq}';
    final p = _Pending(def.name, null);
    _pending[id] = p;
    host.send(topic, frames.pub(topic, {'id': id, ...args}));
    return _wait(id, p, def.timeout);
  }

  Future<ToolResult> _wait(String id, _Pending p, Duration timeout) async {
    try {
      return await p.completer.future.timeout(timeout, onTimeout: () {
        p.cancel?.call(ToolReason.timeout);
        return ToolResult.aborted(ToolReason.timeout);
      });
    } finally {
      _pending.remove(id);
    }
  }

  void _finish(String id, ToolResult r) {
    final p = _pending.remove(id);
    if (p != null && !p.completer.isCompleted) p.completer.complete(r);
  }

  /// The result of a command (`/speech/say/result`, `/robot_face/expression/result`,
  /// `/camera/snapshot/result`).
  void onCommandResult(Map<String, dynamic> frame) {
    final d = frames.msgOf(frame);
    final id = d['id'];
    final status = d['status'];
    if (id is! String || status is! String || !_pending.containsKey(id)) return;
    if (_pending[id]!.owner != null) return;
    if (status == 'accepted') return; // still saying it
    final mime = d['mime'], image = d['data'];
    final photo = mime is String && image is String && image.isNotEmpty;
    _finish(
        id,
        ToolResult(status,
            reason: frames.textOf(d, 'reason'),
            content: photo ? 'The photo the robot\'s camera took just now.' : null,
            image: photo ? ToolImage(mime, image) : null));
  }

  // ── extensions ──────────────────────────────────────────────────────────
  /// `/tools/list` from an extension ([owner]): its list replaces what it sent before.
  void register(Object owner, Map<String, dynamic> frame, void Function(String) send) {
    final msg = frames.msgOf(frame);
    final id = frames.textOf(msg, 'id');
    final list = msg['tools'] ?? const [];
    final accepted = <String>[];
    final rejected = <Map<String, String>>[];
    if (list is! List) {
      rejected.add({'name': '', 'reason': 'invalid: tools must be a list'});
    } else {
      _registered.removeWhere((_, r) => identical(r.$2, owner));
      for (final j in list) {
        final (def, why) = ToolDef.parse(j);
        final name = j is Map && j['name'] is String ? j['name'] as String : '';
        if (def == null) {
          rejected.add({'name': name, 'reason': 'invalid: $why'});
        } else if (BuiltinTools.names.contains(def.name) || _registered.containsKey(def.name)) {
          rejected.add({'name': def.name, 'reason': 'duplicate'});
        } else {
          _registered[def.name] = (def, owner, send);
          accepted.add(def.name);
        }
      }
    }
    send(frames.pub('/tools/status', {if (id != null) 'id': id, 'accepted': accepted, 'rejected': rejected}));
    host.log('tools: registered ${accepted.isEmpty ? 'none' : accepted.join(', ')}'
        '${rejected.isEmpty ? '' : '; rejected ${rejected.map((r) => '${r['name']} (${r['reason']})').join(', ')}'}');
    onToolsChanged?.call();
  }

  /// `/tools/result` from an extension.
  void onToolResult(Object owner, Map<String, dynamic> frame) {
    final d = frames.msgOf(frame);
    final id = d['id'];
    final status = d['status'];
    if (id is! String || status is! String) return;
    final p = _pending[id];
    if (p == null || !identical(p.owner, owner)) return;
    if (status == 'accepted') return;
    var content = frames.textOf(d, 'content');
    ToolImage? image;
    final mime = frames.textOf(d, 'image_mime'), data = frames.textOf(d, 'image_data');
    if (mime != null && data != null) {
      String? dropped;
      if (!permissions.allowCamera) {
        dropped = 'the settings do not allow tools to see pictures';
      } else if (!mime.startsWith('image/')) {
        dropped = 'it was not a picture ($mime)';
      } else if (data.length > maxImageBase64) {
        dropped = 'it was larger than ${maxImageBase64 ~/ 1000000} MB';
      } else {
        image = ToolImage(mime, data);
      }
      if (dropped != null) {
        content = '${content ?? ''}${content == null ? '' : ' '}(The tool sent a picture; it was left out: $dropped.)';
        host.log('tools: a picture from an extension was left out: $dropped');
      }
    }
    _finish(id, ToolResult(status, reason: frames.textOf(d, 'reason'), content: content, image: image));
  }

  /// The most base64 text of a picture an extension may send with a result.
  static const maxImageBase64 = 2000000;

  /// An extension left: its tools go, its calls end.
  void removeOwner(Object owner) {
    for (final e in _pending.entries.toList()) {
      if (identical(e.value.owner, owner)) _finish(e.key, ToolResult.aborted(ToolReason.extensionDisconnected));
    }
    final before = _registered.length;
    _registered.removeWhere((_, r) => identical(r.$2, owner));
    if (_registered.length != before) {
      host.log('tools: an extension left; ${before - _registered.length} tool(s) removed');
      onToolsChanged?.call();
    }
  }

  static String _short(String s) => s.length > 200 ? '${s.substring(0, 200)}…' : s;
}
