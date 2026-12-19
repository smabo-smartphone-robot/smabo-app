import 'dart:convert';
import 'dart:typed_data';

import 'package:dartcv4/dartcv.dart' as cv;
import 'package:flutter_test/flutter_test.dart';
import 'package:smabo/core/vision/snapshot.dart';
import 'package:smabo/core/wire/commands.dart';

void main() {
  test('in an isolate, as the app does it', () async {
    final (_, png) = cv.imencode('.png', cv.Mat.zeros(90, 160, cv.MatType.CV_8UC3));
    expect((await snapshotInBackground(png))!.sublist(0, 2), [0xff, 0xd8]);
  });

  test('a camera still becomes a small JPEG', () {
    final (_, png) = cv.imencode('.png', cv.Mat.zeros(1080, 1920, cv.MatType.CV_8UC3));
    final jpeg = snapshotJpeg(png)!;
    expect(jpeg.sublist(0, 2), [0xff, 0xd8]);
    final back = cv.imdecode(jpeg, cv.IMREAD_COLOR);
    expect((back.cols, back.rows), (768, 432));
    expect(snapshotJpeg(Uint8List.fromList([1, 2, 3])), isNull);
    final r = jsonDecode(snapshotResult('h1', jpeg)['data'] as String) as Map;
    expect((r['id'], r['status'], r['mime']), ('h1', 'succeeded', 'image/jpeg'));
    expect(base64Decode(r['data'] as String), jpeg);
  });
}
