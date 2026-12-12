// VisionService end to end without a phone: a camera still from the fixture →
// the detector isolate → the topics the earlier Python server used to send.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:smabo/services/vision_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('ArUco in a camera still drives detections, gaze, servo and base', () async {
    SharedPreferences.setMockInitialValues({});
    final scene = File('test/fixtures/vision_scene.png').readAsBytesSync();
    final sent = <String, Map<String, dynamic>>{};
    final got = Completer<void>();
    Map<String, dynamic>? lookAt;
    String? said;
    final v = VisionService(
      publish: (t, m) {
        sent[t] = m;
        if (t == '/cmd_vel' && !got.isCompleted) got.complete();
      },
      captureFrame: () async => scene,
      onLookAt: (m) => lookAt = m,
      onSay: (s) => said = s,
    );
    await v.handleConfig({
      'data': jsonEncode({
        'enabled': true, 'mode': 'aruco', 'speak': true,
        'behaviors': {'look_at': true, 'servo': true, 'drive': true},
      })
    });
    // the merged settings go back out for smabo-web
    expect(jsonDecode(sent['/vision/config']!['data'] as String)['mode'], 'aruco');
    v.handleEsp32Config({'data': jsonEncode({'servos': {'joints': {'head_pan': {}}}})});
    v.setCameraOn(true);
    await got.future.timeout(const Duration(seconds: 20));
    v.dispose();

    final det = sent['/vision/detections']!['detections'] as List;
    expect(det.single['results'][0]['hypothesis']['class_id'], '7');
    expect(sent['/vision/markers'], {'data': '7'});
    expect(sent['/servo/command']!['joint_names'], ['head_pan']);
    // marker is right of centre → turn right (negative angular.z)
    expect((sent['/cmd_vel']!['angular'] as Map)['z'], lessThan(0));
    // same sign as the earlier Python version's bbox_to_direction (target right of centre → +y)
    expect(lookAt?['pose']['position']['y'], greaterThan(0));
    expect(said, '7');
  });
}
