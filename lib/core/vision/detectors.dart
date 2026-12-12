/// OpenCV detectors (dartcv4): the CV half of the earlier Python server's
/// `vision.py`, with the same parameters, so results match it.
///
/// Runs anywhere dartcv4 runs (the phone, or `flutter test` on a PC). Kept free
/// of Flutter so it can run in a background isolate.
library;

import 'dart:math' as math;
import 'dart:typed_data';

import 'package:dartcv4/dartcv.dart' as cv;

import 'vision_logic.dart';

/// Frames wider than this are downscaled before detection (bboxes are scaled
/// back), as the earlier Python version's DETECT_MAX_W.
const detectMaxW = 640;

/// Dictionaries scanned when `aruco_dict` is "ALL" / "ANY" / "AUTO".
const arucoAllDicts = [
  'DICT_4X4_1000', 'DICT_5X5_1000', 'DICT_6X6_1000', 'DICT_7X7_1000',
  'DICT_ARUCO_ORIGINAL', 'DICT_APRILTAG_36h11',
];

/// Result of one frame: detections in original-image pixels, the recognised
/// strings (AR ids / QR text), and the original image size.
class DetectResult {
  const DetectResult(this.detections, this.strings, this.width, this.height);
  final List<Detection> detections;
  final List<String> strings;
  final int width, height;
}

/// OpenCV hue (0–179) of an RGB colour, as `cv2.cvtColor(..., BGR2HSV)` gives it.
int rgbToCvHue(List<int> rgb) {
  final r = rgb[0] / 255, g = rgb[1] / 255, b = rgb[2] / 255;
  final mx = math.max(r, math.max(g, b)), mn = math.min(r, math.min(g, b));
  final d = mx - mn;
  if (d == 0) return 0;
  double h;
  if (mx == r) {
    h = 60 * (g - b) / d;
  } else if (mx == g) {
    h = 120 + 60 * (b - r) / d;
  } else {
    h = 240 + 60 * (r - g) / d;
  }
  if (h < 0) h += 360;
  return (h / 2).round() % 180;
}

/// Holds the detector objects that are costly to create (cached per dictionary,
/// and the face cascade). One per isolate.
class Detectors {
  Detectors({this.faceCascadePath});

  /// Path of `haarcascade_frontalface_default.xml` on disk (face mode).
  final String? faceCascadePath;

  final Map<String, cv.ArucoDetector?> _aruco = {};
  cv.CascadeClassifier? _face;
  cv.QRCodeDetector? _qr;

  /// Decode an encoded image (PNG / JPEG) and run the configured detector.
  DetectResult? detectEncoded(Uint8List bytes, VisionConfig cfg) {
    final img = cv.imdecode(bytes, cv.IMREAD_COLOR);
    try {
      if (img.isEmpty) return null;
      return detect(img, cfg);
    } finally {
      img.dispose();
    }
  }

  /// Run the configured detector on a BGR image.
  DetectResult detect(cv.Mat bgr, VisionConfig cfg) {
    final w = bgr.cols, h = bgr.rows;
    var small = bgr;
    var inv = 1.0;
    if (detectMaxW > 0 && w > detectMaxW) {
      final k = detectMaxW / w;
      small = cv.resize(bgr, (detectMaxW, (h * k).toInt()));
      inv = 1 / k;
    }
    try {
      var (d, s) = switch (cfg.mode) {
        'aruco' => _detectAruco(small, cfg.arucoDict),
        'color' => (_detectColor(small, cfg), <String>[]),
        'qr' => _detectQr(small),
        'face' => (_detectFace(small), <String>[]),
        _ => (<Detection>[], <String>[]),
      };
      (d, s) = filterMinSize(d, s, cfg.minAreaFrac, small.cols, small.rows);
      if (inv != 1.0) d = [for (final x in d) x.scaled(inv)];
      return DetectResult(d, s, w, h);
    } finally {
      if (!identical(small, bgr)) small.dispose();
    }
  }

  // ── ArUco ────────────────────────────────────────────────────────────────
  cv.ArucoDetector? _arucoFor(String name) => _aruco.putIfAbsent(name, () {
        final type = cv.PredefinedDictionaryType.values.where((t) => t.name == name).firstOrNull;
        if (type == null) return null;
        return cv.ArucoDetector.create(
            cv.ArucoDictionary.predefined(type), cv.ArucoDetectorParameters.empty());
      });

  (List<Detection>, List<String>) _detectAruco(cv.Mat img, String dictName) {
    final all = ['ALL', 'ANY', 'AUTO'].contains(dictName.toUpperCase());
    final names = all ? arucoAllDicts : [dictName];
    var found = <Detection>[];
    for (final n in names) {
      final det = _arucoFor(n);
      if (det == null) continue;
      final (corners, ids, _) = det.detectMarkers(img);
      for (var i = 0; i < ids.length; i++) {
        final pts = corners[i];
        final xs = pts.map((p) => p.x), ys = pts.map((p) => p.y);
        final x0 = xs.reduce(math.min), x1 = xs.reduce(math.max);
        final y0 = ys.reduce(math.min), y1 = ys.reduce(math.max);
        found.add(Detection('${ids[i]}', 1.0, (x0 + x1) / 2, (y0 + y1) / 2, x1 - x0, y1 - y0));
      }
    }
    if (names.length > 1) found = dedupDetections(found);
    final strings = <String>[];
    for (final d in found) {
      if (!strings.contains(d.classId)) strings.add(d.classId);
    }
    return (found, strings);
  }

  // ── colour ───────────────────────────────────────────────────────────────
  List<Detection> _detectColor(cv.Mat bgr, VisionConfig cfg) {
    final List<(List<int>, List<int>)> ranges;
    final String label;
    if (cfg.colorRgb != null) {
      ranges = hsvRangesAround(rgbToCvHue(cfg.colorRgb!), cfg.colorHueTol, cfg.colorSMin, cfg.colorVMin);
      label = rgbToHex(cfg.colorRgb!);
    } else {
      ranges = colorHsv[cfg.color] ?? const [];
      label = cfg.color;
    }
    if (ranges.isEmpty) return const [];
    final hsv = cv.cvtColor(bgr, cv.COLOR_BGR2HSV);
    cv.Mat? mask;
    for (final (lo, hi) in ranges) {
      final m = cv.inRangebyScalar(hsv, cv.Scalar(lo[0].toDouble(), lo[1].toDouble(), lo[2].toDouble(), 0),
          cv.Scalar(hi[0].toDouble(), hi[1].toDouble(), hi[2].toDouble(), 0));
      if (mask == null) {
        mask = m;
      } else {
        final or = cv.bitwiseOR(mask, m);
        mask.dispose();
        m.dispose();
        mask = or;
      }
    }
    hsv.dispose();
    final kernel = cv.getStructuringElement(cv.MORPH_RECT, (5, 5));
    final opened = cv.morphologyEx(mask!, cv.MORPH_OPEN, kernel);
    mask.dispose();
    kernel.dispose();
    final (contours, _) = cv.findContours(opened, cv.RETR_EXTERNAL, cv.CHAIN_APPROX_SIMPLE);
    opened.dispose();
    final areaTotal = (bgr.cols * bgr.rows).toDouble();
    final out = <Detection>[];
    for (final c in contours) {
      final a = cv.contourArea(c);
      if (a < 1.0) continue;
      final r = cv.boundingRect(c);
      out.add(Detection(label, math.min(1.0, a / areaTotal * 50.0), r.x + r.width / 2, r.y + r.height / 2,
          r.width.toDouble(), r.height.toDouble()));
    }
    return out;
  }

  // ── QR ───────────────────────────────────────────────────────────────────
  (List<Detection>, List<String>) _detectQr(cv.Mat bgr) {
    final qr = _qr ??= cv.QRCodeDetector.empty();
    final dets = <Detection>[], strings = <String>[];
    final bool ok;
    final List<String> texts;
    final cv.VecPoint points;
    try {
      (ok, texts, points, _) = qr.detectAndDecodeMulti(bgr);
    } catch (_) {
      return (dets, strings);
    }
    if (!ok) return (dets, strings);
    final pts = points.toList();
    for (var i = 0; i < texts.length && (i + 1) * 4 <= pts.length; i++) {
      final quad = pts.sublist(i * 4, i * 4 + 4);
      final xs = quad.map((p) => p.x), ys = quad.map((p) => p.y);
      final x0 = xs.reduce(math.min), x1 = xs.reduce(math.max);
      final y0 = ys.reduce(math.min), y1 = ys.reduce(math.max);
      final text = texts[i];
      dets.add(Detection(text.isEmpty ? 'qr' : text, 1.0, (x0 + x1) / 2, (y0 + y1) / 2,
          (x1 - x0).toDouble(), (y1 - y0).toDouble()));
      if (text.isNotEmpty) strings.add(text);
    }
    return (dets, strings);
  }

  // ── face (Haar cascade) ──────────────────────────────────────────────────
  List<Detection> _detectFace(cv.Mat bgr) {
    final path = faceCascadePath;
    if (path == null) return const [];
    final cas = _face ??= cv.CascadeClassifier.fromFile(path);
    final gray = cv.cvtColor(bgr, cv.COLOR_BGR2GRAY);
    final faces = cas.detectMultiScale(gray, scaleFactor: 1.2, minNeighbors: 5, minSize: (40, 40));
    gray.dispose();
    return [
      for (final r in faces)
        Detection('face', 1.0, r.x + r.width / 2, r.y + r.height / 2, r.width.toDouble(), r.height.toDouble())
    ];
  }
}
