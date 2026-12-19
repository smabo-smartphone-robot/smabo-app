import 'dart:isolate';
import 'dart:typed_data';

import 'package:dartcv4/dartcv.dart' as cv;

/// The longer side of the photo given to the LLM, in pixels: enough to see
/// things and read large text, and small to send.
const snapshotMaxSide = 768;

/// A camera still (PNG or JPEG) as a JPEG of at most [snapshotMaxSide], or null
/// when it cannot be read. Slow for a big still: use [snapshotInBackground].
Uint8List? snapshotJpeg(Uint8List encoded) {
  final img = cv.imdecode(encoded, cv.IMREAD_COLOR);
  if (img.isEmpty) return null;
  final long = img.cols > img.rows ? img.cols : img.rows;
  final k = long > snapshotMaxSide ? snapshotMaxSide / long : 1.0;
  final small = k < 1
      ? cv.resize(img, ((img.cols * k).round(), (img.rows * k).round()), interpolation: cv.INTER_AREA)
      : img;
  final (ok, jpeg) = cv.imencode('.jpg', small, params: cv.VecI32.fromList([cv.IMWRITE_JPEG_QUALITY, 80]));
  return ok ? jpeg : null;
}

/// [snapshotJpeg] in an isolate. A function of its own on purpose: a closure
/// written inside a method also carries the object it is in, which cannot be sent.
Future<Uint8List?> snapshotInBackground(Uint8List encoded) => Isolate.run(() => snapshotJpeg(encoded));
