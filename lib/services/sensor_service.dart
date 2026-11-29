import 'dart:async';
import 'dart:math' as math;

import 'package:geolocator/geolocator.dart';
import 'package:sensors_plus/sensors_plus.dart';
import 'package:vector_math/vector_math_64.dart' as vm;

import '../core/wire/ros_compat.dart';

/// A snapshot of the latest IMU values (SI units) for previews.
class ImuSample {
  const ImuSample(this.accel, this.gyro, this.roll, this.pitch, this.yaw,
      [this.stamp]);
  final List<double> accel; // m/s^2
  final List<double> gyro; // rad/s
  final double roll, pitch, yaw; // rad
  final DateTime? stamp; // when the gyroscope sample was measured
}

/// Turns accelerometer + gyroscope events into IMU samples, one per gyroscope
/// event, at most [rateHz], stamped with that event's measurement time.
///
/// The phone's sensor events carry the time they were measured (sensors_plus
/// maps the platform's sensor clock onto the wall clock). Visual-inertial
/// odometry pairs each camera frame with the IMU samples around it, so the
/// stamp must be that time, not when the sample is sent. Orientation is
/// integrated from the gyroscope over the time between samples and pulled
/// toward gravity from the accelerometer (complementary filter).
class ImuFusion {
  ImuFusion(this.rateHz);

  final int rateHz;
  List<double> _accel = [0, 0, 9.81];
  double _roll = 0, _pitch = 0, _yaw = 0;
  DateTime? _last; // stamp of the last sample out

  void onAccel(double x, double y, double z) => _accel = [x, y, z];

  /// The sample for a gyroscope event measured at [t], or null when it comes
  /// sooner than [rateHz] allows (Android may deliver faster than asked) or
  /// out of order.
  ImuSample? onGyro(double x, double y, double z, DateTime t) {
    final last = _last;
    if (last != null) {
      final dt = t.difference(last).inMicroseconds / 1e6;
      // 0.8: let samples a little early through, so jitter does not halve the rate
      if (dt < 0.8 / rateHz) return null;
      if (dt <= 1) {
        _roll += x * dt;
        _pitch += y * dt;
        _yaw += z * dt;
      }
    }
    _last = t;
    final ax = _accel[0], ay = _accel[1], az = _accel[2];
    final accelRoll = math.atan2(ay, az);
    final accelPitch = math.atan2(-ax, math.sqrt(ay * ay + az * az));
    const alpha = 0.98;
    _roll = alpha * _roll + (1 - alpha) * accelRoll;
    _pitch = alpha * _pitch + (1 - alpha) * accelPitch;
    return ImuSample(List.of(_accel), [x, y, z], _roll, _pitch, _yaw, t);
  }
}

/// Publishes phone IMU (`sensor_msgs/Imu`) and GPS (`sensor_msgs/NavSatFix`)
/// to the brain device. Each stream is independently toggled and can run from any
/// app mode.
///
/// The caller supplies a [publish] sink (topic, msg) — wired to the brain
/// [WsClient]. The IMU is sent once per gyroscope event (see [ImuFusion]); the
/// on-screen preview gets at most [previewHz] of them.
class SensorService {
  SensorService(this._publish);

  final void Function(String topic, Map<String, dynamic> msg) _publish;

  static const previewHz = 20;

  StreamSubscription<AccelerometerEvent>? _accelSub;
  StreamSubscription<GyroscopeEvent>? _gyroSub;
  StreamSubscription<Position>? _gpsSub;
  DateTime? _lastPreview;

  bool _imuOn = false;
  bool _gpsOn = false;
  bool get imuOn => _imuOn;
  bool get gpsOn => _gpsOn;

  // Latest values + live streams for on-screen previews.
  final _imuController = StreamController<ImuSample>.broadcast();
  final _gpsController = StreamController<Position>.broadcast();
  ImuSample? lastImu;
  Position? lastGps;
  Stream<ImuSample> get imuStream => _imuController.stream;
  Stream<Position> get gpsStream => _gpsController.stream;

  // ----------------------------------------------------------------- IMU
  /// Starts the IMU at [rateHz], or restarts it at that rate when running.
  void startImu({int rateHz = 100}) {
    if (_imuOn) stopImu();
    _imuOn = true;
    final fusion = ImuFusion(rateHz);
    final period = Duration(microseconds: (1e6 / rateHz).round());
    _accelSub = accelerometerEventStream(samplingPeriod: period)
        .listen((e) => fusion.onAccel(e.x, e.y, e.z));
    _gyroSub = gyroscopeEventStream(samplingPeriod: period).listen((e) {
      final s = fusion.onGyro(e.x, e.y, e.z, e.timestamp);
      if (s != null) _publishImu(s);
    });
  }

  void stopImu() {
    _imuOn = false;
    _accelSub?.cancel();
    _gyroSub?.cancel();
    _accelSub = null;
    _gyroSub = null;
  }

  void _publishImu(ImuSample s) {
    final q = quaternionFromEuler(s.roll, s.pitch, s.yaw);
    _publish(
      RosTopics.imu,
      RosMessages.imu(
        orientation: vm.Quaternion(q.x, q.y, q.z, q.w),
        angularVelocity: s.gyro,
        linearAcceleration: s.accel,
        stamp: s.stamp,
      ),
    );
    lastImu = s;
    final now = DateTime.now();
    final last = _lastPreview;
    if (last != null &&
        now.difference(last).inMicroseconds < 1e6 / previewHz) {
      return;
    }
    _lastPreview = now;
    if (!_imuController.isClosed) _imuController.add(s);
  }

  // ----------------------------------------------------------------- GPS
  Future<bool> startGps() async {
    if (_gpsOn) return true;
    final ok = await _ensureLocationPermission();
    if (!ok) return false;
    _gpsOn = true;
    _gpsSub = Geolocator.getPositionStream(
      locationSettings: const LocationSettings(
        accuracy: LocationAccuracy.high,
        distanceFilter: 0,
      ),
    ).listen(_publishGps);
    return true;
  }

  void stopGps() {
    _gpsOn = false;
    _gpsSub?.cancel();
    _gpsSub = null;
  }

  void _publishGps(Position p) {
    _publish(
      RosTopics.gps,
      RosMessages.navSatFix(
        latitude: p.latitude,
        longitude: p.longitude,
        altitude: p.altitude,
        horizontalAccuracy: p.accuracy,
      ),
    );
    lastGps = p;
    if (!_gpsController.isClosed) _gpsController.add(p);
  }

  Future<bool> _ensureLocationPermission() async {
    if (!await Geolocator.isLocationServiceEnabled()) return false;
    var perm = await Geolocator.checkPermission();
    if (perm == LocationPermission.denied) {
      perm = await Geolocator.requestPermission();
    }
    return perm == LocationPermission.always ||
        perm == LocationPermission.whileInUse;
  }

  void dispose() {
    stopImu();
    stopGps();
    _imuController.close();
    _gpsController.close();
  }
}
