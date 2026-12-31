// The app's image processing.
// Expected values were taken by running that vision.py on test/fixtures/vision_scene.png
// (QR "smabo-test", a red circle, ArUco DICT_4X4_50 id 7) and on the same inputs.
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:smabo/core/vision/detectors.dart';
import 'package:smabo/core/vision/vision_logic.dart';

void main() {
  group('detectors', () {
    final scene = File('test/fixtures/vision_scene.png').readAsBytesSync();
    final det = Detectors(faceCascadePath: 'assets/vision/haarcascade_frontalface_default.xml');

    DetectResult run(Map<String, dynamic> raw) => det.detectEncoded(scene, VisionConfig(raw))!;

    void expectOne(DetectResult r, String id, double cx, double cy, double w, double h) {
      expect(r.detections, hasLength(1));
      final d = r.detections.single;
      expect([d.classId, d.cx, d.cy, d.w, d.h], [id, cx, cy, w, h]);
      expect((r.width, r.height), (640, 480));
    }

    test('ArUco', () {
      final r = run({'mode': 'aruco'});
      expectOne(r, '7', 509.5, 349.5, 139, 139);
      expect(r.strings, ['7']);
    });

    test('ArUco, every dictionary', () {
      final r = run({'mode': 'aruco', 'aruco_dict': 'ALL'});
      expectOne(r, '7', 509.5, 349.5, 139, 139);
    });

    test('QR', () {
      final r = run({'mode': 'qr'});
      expectOne(r, 'smabo-test', 114.5, 114.5, 125, 125);
      expect(r.strings, ['smabo-test']);
    });

    test('colour preset and palette colour', () {
      expectOne(run({'mode': 'color', 'color': 'red'}), 'red', 480.5, 100.5, 99, 99);
      expectOne(run({'mode': 'color', 'color_rgb': '#e00000'}), '#e00000', 480.5, 100.5, 99, 99);
      expect(run({'mode': 'color', 'color': 'blue'}).detections, isEmpty);
    });

    test('face cascade loads and runs (no face in the scene)', () {
      expect(run({'mode': 'face'}).detections, isEmpty);
    });

    test('min size drops small detections', () {
      expect(run({'mode': 'qr', 'min_area_frac': 0.1}).strings, isEmpty);
    });
  });

  group('policy', () {
    test('direction, cmd_vel and servo match vision.py', () {
      final dir = bboxToDirection(480, 100, 640, 480, 60);
      expect(dir.$1, closeTo(0.9386129675734755, 1e-12));
      expect(dir.$2, closeTo(0.2515005866666923, 1e-12));
      expect(dir.$3, closeTo(0.23612105371868766, 1e-12));

      final cfg = VisionConfig({'behaviors': {'servo': true, 'drive': true}});
      final tw = toCmdVel(const Detection('x', 1, 480, 100, 100, 100), 640, 480, cfg, t: 0);
      expect(tw['linear']['x'], closeTo(0.2, 1e-12));
      expect(tw['angular']['z'], closeTo(-0.75, 1e-12));

      final sv = directionToServo(dir, cfg, {'sec': 0, 'nanosec': 0}, jointAngles: {'head_pan': 0.1}, t: 0)!;
      expect(sv['joint_names'], ['head_pan', 'head_tilt']);
      expect(sv['points'][0]['positions'][0], closeTo(0.2308996938995747, 1e-12));
      final tilt = 0.5 * math.atan2(dir.$3, math.sqrt(dir.$1 * dir.$1 + dir.$2 * dir.$2));
      expect(sv['points'][0]['positions'][1], closeTo(tilt, 1e-12));
      // a robot without the tilt joint gets the pan only
      final pan = directionToServo(dir, cfg, {'sec': 0, 'nanosec': 0}, jointsAvailable: {'head_pan'}, t: 0)!;
      expect(pan['joint_names'], ['head_pan']);
    });

    test('no target stops the base', () {
      final tw = toCmdVel(null, 640, 480, VisionConfig(), t: 0);
      expect(tw['linear']['x'], 0.0);
      expect(tw['angular']['z'], 0.0);
    });

    test('servo skips joints the robot does not have', () {
      final cfg = VisionConfig();
      expect(directionToServo((1, 0, 0), cfg, {}, jointsAvailable: {'arm'}, t: 0), isNull);
    });

    test('target: preferred id, else the largest', () {
      const a = Detection('1', 1, 0, 0, 10, 10), b = Detection('2', 1, 0, 0, 20, 20);
      expect(pickTarget([a, b], null), b);
      expect(pickTarget([a, b], '1'), a);
      expect(pickTarget([], null), isNull);
    });

    test('config: partial update merges nested keys; values are clamped', () {
      final base = VisionConfig({'behaviors': {'servo': true, 'drive': true}}).toJson();
      final merged = VisionConfig(mergeConfig(base, {'behaviors': {'servo': false}, 'capture_fps': 99}));
      expect((merged.doLookAt, merged.doServo, merged.doDrive), (true, false, true));
      expect(merged.captureFps, 30.0);
      expect(VisionConfig({'mode': 'nope'}).mode, 'off');
    });

    test('OpenCV hue of an RGB colour', () {
      expect(rgbToCvHue([255, 0, 0]), 0);
      expect(rgbToCvHue([0, 255, 0]), 60);
      expect(rgbToCvHue([0, 0, 255]), 120);
      expect([for (final (lo, hi) in hsvRangesAround(0, 12, 70, 60)) [lo, hi]], [
        [[0, 70, 60], [12, 255, 255]],
        [[168, 70, 60], [179, 255, 255]],
      ]);
    });
  });
}
