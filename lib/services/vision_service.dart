import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../core/vision/detectors.dart';
import '../core/vision/vision_logic.dart';
import '../core/wire/ros_compat.dart';

/// The app's own image processing (moved here from the earlier Python
/// server's `vision_pipeline.py`).
///
/// smabo-web sets it with `/vision/config` (the same JSON as before). While
/// it is on and the camera runs, the service grabs camera stills, runs the
/// detector in a background isolate, and sends:
///  - `/vision/detections` (Detection2DArray) and `/vision/markers` → web
///  - `/look_at` → the face's gaze (inside the app, via [onLookAt])
///  - `/servo/command`, `/cmd_vel` → ESP32 (the hub delivers them)
///  - with `speak`, the AR ids / QR text → [onSay]
class VisionService {
  VisionService({
    required this.publish,
    required this.captureFrame,
    required this.onLookAt,
    required this.onSay,
    this.log,
  });

  final void Function(String topic, Map<String, dynamic> msg) publish;
  final Future<Uint8List?> Function() captureFrame;
  final void Function(Map<String, dynamic> poseStamped) onLookAt;
  final void Function(String text) onSay;
  final void Function(String msg)? log;

  static const _prefsKey = 'smabo_vision_config';

  /// `captureFrame` encodes a PNG per still, so the rate is kept modest.
  static const maxFps = 10.0;

  VisionConfig config = VisionConfig();

  final _panPid = PidState(), _tiltPid = PidState();
  final _driveAngPid = PidState(), _driveLinPid = PidState();
  int _servoLost = 0, _driveLost = 0, _lastCount = -1;
  String? _lastSpoken;
  Set<String> _joints = {};
  Map<String, double> _jointAngles = {};

  _Worker? _worker;
  Timer? _timer;
  bool _busy = false;
  bool _cameraOn = false;
  final _clock = Stopwatch()..start();

  // ── settings ──────────────────────────────────────────────────────────────
  Future<void> load() async {
    final p = await SharedPreferences.getInstance();
    final raw = p.getString(_prefsKey);
    if (raw != null) {
      try {
        config = VisionConfig(Map<String, dynamic>.from(jsonDecode(raw) as Map));
      } catch (_) {}
    }
  }

  /// Send the current settings (smabo-web shows them; the hub keeps the last
  /// one for browsers that join later).
  void announceConfig() => publish('/vision/config', {'data': jsonEncode(config.toJson())});

  /// `/vision/config` from smabo-web: a partial update, merged and saved.
  Future<void> handleConfig(Map<String, dynamic> msg) async {
    Object? patch = msg['data'];
    if (patch is String) {
      try {
        patch = jsonDecode(patch);
      } on FormatException {
        log?.call('⚠️ vision config: data is not JSON; ignored');
        return;
      }
    }
    if (patch is! Map) return;
    config = VisionConfig(mergeConfig(config.toJson(), Map<String, dynamic>.from(patch)));
    announceConfig();
    _reschedule();
    final p = await SharedPreferences.getInstance();
    await p.setString(_prefsKey, jsonEncode(config.toJson()));
  }

  /// `/joints` (std_msgs/String JSON): the joints that exist.
  void handleJoints(Map<String, dynamic> msg) {
    try {
      final joints = (jsonDecode(msg['data'] as String) as Map)['joints'] as List;
      _joints = {for (final j in joints) (j as Map)['name'] as String};
    } catch (_) {}
  }

  /// `/joint_states`: the current angles (rad), for the servo policy.
  void handleJointStates(Map<String, dynamic> msg) {
    final names = msg['name'], pos = msg['position'];
    if (names is! List || pos is! List) return;
    // only the joints this message has: each device sends its own
    _jointAngles = {
      ..._jointAngles,
      for (var i = 0; i < names.length && i < pos.length; i++)
        if (pos[i] is num) names[i] as String: (pos[i] as num).toDouble()
    };
  }

  /// Whether the camera is running (frames can be taken).
  void setCameraOn(bool on) {
    _cameraOn = on;
    _reschedule();
  }

  // ── running ───────────────────────────────────────────────────────────────
  void _reschedule() {
    _timer?.cancel();
    _timer = null;
    if (!config.active || !_cameraOn) return;
    final fps = config.captureFps.clamp(1.0, maxFps);
    _timer = Timer.periodic(Duration(milliseconds: (1000 / fps).round()), (_) => _tick());
  }

  Future<void> _tick() async {
    if (_busy) return; // drop frames while one is in progress
    _busy = true;
    try {
      final cfg = config;
      final png = await captureFrame();
      if (png == null || !cfg.active) return;
      final worker = _worker ??= await _Worker.start(await _cascadePath());
      final r = await worker.detect(png, cfg.toJson());
      if (r == null) return;
      _deliver(r, cfg);
    } catch (e) {
      log?.call('⚠️ vision: $e');
    } finally {
      _busy = false;
    }
  }

  void _deliver(DetectResult r, VisionConfig cfg) {
    final stamp = rosTimeNow();
    final t = _clock.elapsedMicroseconds / 1e6;
    final dets = r.detections;
    publish('/vision/detections', toDetection2DArray(dets, 'camera', stamp, r.width, r.height));
    if (r.strings.isNotEmpty) publish('/vision/markers', {'data': r.strings.join(',')});

    final target = pickTarget(dets, cfg.targetMarkerId);
    _trackLost(target != null, cfg);
    if (target != null) {
      final dir = bboxToDirection(target.cx, target.cy, r.width, r.height, cfg.hfovDeg);
      if (cfg.doLookAt) onLookAt(directionToLookAt(dir, 'base_link', stamp));
      if (cfg.doServo) {
        final servo = directionToServo(dir, cfg, stamp,
            jointsAvailable: _joints.isEmpty ? null : _joints,
            jointAngles: _jointAngles,
            panPid: _panPid,
            tiltPid: _tiltPid,
            t: t);
        if (servo != null) publish('/servo/command', servo);
      }
    }
    // Drive sends a stop when the target is lost, so the base never runs on.
    if (cfg.doDrive) {
      publish('/cmd_vel', toCmdVel(target, r.width, r.height, cfg, angPid: _driveAngPid, linPid: _driveLinPid, t: t));
    }
    if (cfg.speak && r.strings.isNotEmpty) {
      final joined = r.strings.join(',');
      if (joined != _lastSpoken) {
        _lastSpoken = joined;
        onSay(joined);
      }
    }
    if (dets.length != _lastCount) {
      _lastCount = dets.length;
      log?.call('👁 vision[${cfg.mode}] ${r.width}x${r.height}: ${dets.length} detection(s)');
    }
  }

  /// Reset the PIDs only when the target stays lost past the tolerance.
  void _trackLost(bool found, VisionConfig cfg) {
    if (found) {
      _servoLost = _driveLost = 0;
      return;
    }
    if (++_servoLost > cfg.servoLostTolerance) {
      _panPid.reset();
      _tiltPid.reset();
    }
    if (++_driveLost > cfg.driveLostTolerance) {
      _driveAngPid.reset();
      _driveLinPid.reset();
    }
  }

  /// The Haar cascade is an asset; OpenCV needs it as a file.
  static Future<String> _cascadePath() async {
    final f = File('${Directory.systemTemp.path}/smabo_haarcascade_frontalface_default.xml');
    if (!f.existsSync()) {
      final data = await rootBundle.load('assets/vision/haarcascade_frontalface_default.xml');
      await f.writeAsBytes(data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes), flush: true);
    }
    return f.path;
  }

  void dispose() {
    _timer?.cancel();
    _worker?.close();
    _worker = null;
  }
}

/// A long-lived isolate holding the detectors (they are costly to create).
class _Worker {
  _Worker._(this._isolate, this._send, this._replies);

  final Isolate _isolate;
  final SendPort _send;
  final _ReplyQueue _replies;

  static Future<_Worker> start(String cascadePath) async {
    final rp = ReceivePort();
    final iso = await Isolate.spawn(_main, (rp.sendPort, cascadePath));
    final q = _ReplyQueue(rp);
    final send = await q.next as SendPort;
    return _Worker._(iso, send, q);
  }

  Future<DetectResult?> detect(Uint8List png, Map<String, dynamic> cfg) async {
    _send.send((TransferableTypedData.fromList([png]), cfg));
    final r = await _replies.next;
    if (r is String) throw StateError(r);
    if (r == null) return null;
    final (dets, strings, w, h) = r as (List, List, int, int);
    return DetectResult([for (final d in dets) Detection.fromList(d as List)], strings.cast<String>(), w, h);
  }

  void close() {
    _isolate.kill(priority: Isolate.immediate);
    _replies.cancel();
  }

  static void _main((SendPort, String) args) {
    final (reply, path) = args;
    final rp = ReceivePort();
    reply.send(rp.sendPort);
    final det = Detectors(faceCascadePath: path);
    rp.listen((m) {
      final (data, cfg) = m as (TransferableTypedData, Map<String, dynamic>);
      try {
        final r = det.detectEncoded(data.materialize().asUint8List(), VisionConfig(cfg));
        reply.send(r == null ? null : ([for (final d in r.detections) d.toList()], r.strings, r.width, r.height));
      } catch (e) {
        reply.send('$e');
      }
    });
  }
}

/// Minimal ordered reader over a ReceivePort (one reply per request).
class _ReplyQueue {
  _ReplyQueue(Stream stream) {
    _sub = stream.listen((v) {
      if (_waiting.isNotEmpty) {
        _waiting.removeAt(0).complete(v);
      } else {
        _buffer.add(v);
      }
    });
  }

  late final StreamSubscription _sub;
  final _buffer = <Object?>[];
  final _waiting = <Completer<Object?>>[];

  Future<Object?> get next {
    if (_buffer.isNotEmpty) return Future.value(_buffer.removeAt(0));
    final c = Completer<Object?>();
    _waiting.add(c);
    return c.future;
  }

  void cancel() => _sub.cancel();
}
