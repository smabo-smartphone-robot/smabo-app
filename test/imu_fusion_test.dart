import 'package:flutter_test/flutter_test.dart';
import 'package:smabo/core/wire/ros_compat.dart';
import 'package:smabo/services/sensor_service.dart';
import 'package:vector_math/vector_math_64.dart' as vm;

DateTime at(int us) => DateTime.fromMicrosecondsSinceEpoch(1700000000000000 + us);

void main() {
  test('one sample per gyroscope event, stamped with its measurement time', () {
    final f = ImuFusion(100);
    f.onAccel(0.1, 0.2, 9.8);
    final a = f.onGyro(0, 0, 0.5, at(0))!;
    final b = f.onGyro(0, 0, 0.5, at(10000))!;
    expect(a.stamp, at(0));
    expect(b.stamp, at(10000));
    expect(b.accel, [0.1, 0.2, 9.8]);
    expect(b.gyro, [0, 0, 0.5]);
  });

  test('events faster than the rate are dropped, small jitter is not', () {
    final f = ImuFusion(100);
    final out = [
      for (final us in [0, 5000, 10000, 15000, 19000, 30000])
        f.onGyro(0, 0, 0, at(us))?.stamp,
    ].whereType<DateTime>().toList();
    expect(out, [at(0), at(10000), at(19000), at(30000)]);
  });

  test('yaw integrates the gyroscope over the measured time', () {
    final f = ImuFusion(100);
    f.onGyro(0, 0, 1.0, at(0));
    late ImuSample s;
    for (var i = 1; i <= 100; i++) {
      s = f.onGyro(0, 0, 1.0, at(i * 10000))!;
    }
    expect(s.yaw, closeTo(1.0, 1e-9));
  });

  test('the Imu message carries the given stamp', () {
    final msg = RosMessages.imu(
      orientation: vm.Quaternion.identity(),
      angularVelocity: [0, 0, 0],
      linearAcceleration: [0, 0, 9.8],
      stamp: at(1234567),
    );
    final stamp = (msg['header'] as Map)['stamp'] as Map;
    expect(stamp['sec'], 1700000001);
    expect(stamp['nanosec'], 234567000);
  });
}
