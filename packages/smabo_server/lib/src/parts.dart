/// Which parts of the robot are there, told from the data they send.
///
/// The server sees the data of any device that moves the robot, so this works for
/// robots without a microcontroller too. What only the device
/// can know (the servo board) comes from its `GET /status`, when it has one.
library;

/// What one device has sent so far.
class PartsSeen {
  final _turned = <String>{};

  /// It does not measure its wheels any more: what was plugged in then may be gone.
  void forgetWheels() => _turned.clear();

  /// A `/joint_states`: which of [wheels] (`wheel_joints` of `/mobile_robot_info`) turn.
  void onJointStates(Map msg, List<String> wheels) {
    final names = msg['name'], speed = msg['velocity'];
    if (names is! List || speed is! List) return;
    for (var i = 0; i < names.length && i < speed.length; i++) {
      if (wheels.contains(names[i]) && speed[i] is num && speed[i] != 0) _turned.add(names[i] as String);
    }
  }
}

/// A wheel's name in words: its joint without `_wheel_joint` (`left_wheel_joint`: left).
String wheelName(String joint) => joint.endsWith('_wheel_joint') ? joint.substring(0, joint.length - 12) : joint;

/// The parts in words. [sensors]: its distance sensors (the LiDAR too), and
/// whether data comes from each now. [wheels]: the joints of the wheels it
/// sends on `/joint_states`; [wheelSensors]: it measures them now. [servosSilent]:
/// there are servos and they do not read their positions. [status]: the
/// device's `GET /status`, or null.
Map<String, String> partsInWords(
  Iterable<PartsSeen> seen, {
  required Map<String, bool> sensors,
  required List<String> wheels,
  required bool wheelSensors,
  required bool servosSilent,
  Map? status,
}) {
  final enc = status?['encoders'];
  String wheel(String joint) {
    if (!wheelSensors) return 'off';
    final counted = seen.any((s) => s._turned.contains(joint)) || (enc is Map && enc[wheelName(joint)] == true);
    return counted ? 'counting' : 'has not counted yet (the wheel has not turned, or it is not connected)';
  }

  return {
    if (status?['servo_driver'] is bool)
      'servo_driver': status!['servo_driver'] == true ? 'answers' : 'does not answer'
    else if (servosSilent)
      'servo_driver': 'unknown (the device cannot tell)',
    for (final MapEntry(:key, :value) in sensors.entries)
      'distance_sensor $key': value ? 'sending' : 'nothing comes from it',
    if (sensors.isEmpty) 'distance_sensors': 'none (the LiDAR too): there is none, or it is turned off',
    for (final j in wheels) 'encoder_${wheelName(j)}': wheel(j),
  };
}
