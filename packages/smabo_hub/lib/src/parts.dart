/// Which parts of the robot are there, told from the data they send.
///
/// The hub sees the data of any device that moves the robot, so this works for
/// an ESP32 with older firmware and for other robots too. What only the device
/// can know (the servo board) comes from its `GET /status`, when it has one.
library;

/// What one device has sent so far.
class PartsSeen {
  bool _left = false, _right = false;

  /// Its settings (`/config`) say the LiDAR is on; null: it did not say.
  bool? lidarOn;

  void onConfig(Map cfg) {
    final modes = cfg['modes'];
    if (modes is! Map) return;
    if (modes['lidar'] is bool) lidarOn = modes['lidar'] as bool;
    if (modes['encoder_drive'] != true) _left = _right = false; // what was plugged in then may be gone
  }

  void onWheelVel(Map msg) {
    bool turned(Object? v) => v is num && v != 0;
    _left |= turned(msg['left']);
    _right |= turned(msg['right']);
  }
}

/// The parts in words. [scanning]: LiDAR data comes now. [wheelSensors]: the
/// base measures its wheels now; null when it has none to tell about (it knows
/// its own position). [servosSilent]: there are servos and they do not read
/// their positions. [status]: the device's `GET /status`, or null.
Map<String, String> partsInWords(
  Iterable<PartsSeen> seen, {
  required bool scanning,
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
  final on = seen.any((s) => s.lidarOn == true) || status?['lidar'] is bool;
  final off = !on && seen.any((s) => s.lidarOn == false);
  return {
    if (status?['servo_driver'] is bool)
      'servo_driver': status!['servo_driver'] == true ? 'answers' : 'does not answer'
    else if (servosSilent)
      'servo_driver': 'unknown (the device cannot tell)',
    'lidar': scanning
        ? 'sending'
        : on
            ? 'on, but nothing comes from it'
            : off
                ? 'off'
                : 'nothing comes from it (there is none, it is off or not connected)',
    if (wheelSensors != null) ...{
      'encoder_left': wheel('left', seen.any((s) => s._left)),
      'encoder_right': wheel('right', seen.any((s) => s._right)),
    },
  };
}
