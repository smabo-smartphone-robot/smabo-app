// test/odometry_cases.json is copied from smabo-protocol (gen.py); smabo-ros
// checks its own integrator (odom_source:=ros) against the same file.
import 'dart:convert';
import 'dart:io';

import 'package:smabo_server/src/mobile_robot.dart';
import 'package:smabo_server/src/odometry.dart';
import 'package:test/test.dart';

void main() {
  final doc = jsonDecode(File('test/odometry_cases.json').readAsStringSync()) as Map;
  for (final c in (doc['cases'] as List).cast<Map>()) {
    test('odometry: ${c['name']}', () {
      final odom = Odometry()..robot = MobileRobot.fromJson(c['mobile_robot'] as Map);
      final steps = c['steps'] as List;
      final expected = c['expected'] as List;
      for (var i = 0; i < steps.length; i++) {
        final s = (steps[i] as List).map((v) => (v as num).toDouble()).toList();
        final r = odom.integrate(s[0], s[1], s[2]);
        final e = expected[i] as Map?;
        if (e == null) {
          expect(r, isNull, reason: 'step $i');
          continue;
        }
        expect(r, isNotNull, reason: 'step $i');
        for (final (k, v) in [('x', r!.x), ('y', r.y), ('theta', r.theta), ('vx', r.vx), ('wz', r.wz)]) {
          expect(v, closeTo((e[k] as num).toDouble(), 1e-9), reason: 'step $i $k');
        }
        expect((r.odomFrame, r.baseFrame), (e['odom_frame'], e['base_frame']), reason: 'step $i frames');
        expect(buildPoseCovariance(r.cov), [for (final v in e['pose_covariance'] as List) (v as num).toDouble()]);
        expect(buildTwistCovariance(r.cov), [for (final v in e['twist_covariance'] as List) (v as num).toDouble()]);
      }
    });
  }
}
