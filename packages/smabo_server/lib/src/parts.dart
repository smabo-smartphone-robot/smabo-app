/// Which parts of the robot are there, told from the data they send.
///
/// The server sees the data of any device that moves the robot, so this works for
/// robots without a microcontroller too. What only the device
/// can know (the servo board) comes from its `GET /status`, when it has one.
library;

/// What one device has sent so far.
class PartsSeen {
  bool _left = false, _right = false;

  /// It does not measure its wheels any more: what was plugged in then may be gone.
  void forgetWheels() => _left = _right = false;

  void onWheelVel(Map msg) {
    bool turned(Object? v) => v is num && v != 0;
    _left |= turned(msg['left']);
    _right |= turned(msg['right']);
  }
}

/// The parts in words. [sensors]: its distance sensors (the LiDAR too), and
/// whether data comes from each now. [wheelSensors]: the
/// robot measures its wheels now; null when it has none to tell about (it knows
/// its own position). [servosSilent]: there are servos and they do not read
/// their positions. [status]: the device's `GET /status`, or null.
Map<String, String> partsInWords(
  Iterable<PartsSeen> seen, {
  required Map<String, bool> sensors,
  required bool? wheelSensors,
  required bool servosSilent,
  Map? status,
}) {
  final enc = status?['encoders'];
  String wheel(String side, bool counted) => wheelSensors != true
      ? 'off'
      : counted || (enc is Map && enc[side] == true)
          ? 'counting'
          : 'has not counted yet (the wheel has not turned, or it is not connected)';
  return {
    if (status?['servo_driver'] is bool)
      'servo_driver': status!['servo_driver'] == true ? 'answers' : 'does not answer'
    else if (servosSilent)
      'servo_driver': 'unknown (the device cannot tell)',
    for (final MapEntry(:key, :value) in sensors.entries)
      'distance_sensor $key': value ? 'sending' : 'nothing comes from it',
    if (sensors.isEmpty) 'distance_sensors': 'none (the LiDAR too): there is none, or it is turned off',
    if (wheelSensors != null) ...{
      'encoder_left': wheel('left', seen.any((s) => s._left)),
      'encoder_right': wheel('right', seen.any((s) => s._right)),
    },
  };
}
