/// What smabo-mcu says of itself for given settings (its robot_info.py), as
/// the frames it sends.
library;

import 'dart:math' as math;

import 'package:smabo_server/smabo_server.dart';

import 'helpers.dart';

double _rad(num deg) => deg * math.pi / 180;
Map _map(Object? v) => v is Map ? v : const {};

/// The shape of smabo's arm (smabo-mcu's config.py `arms`).
final smaboArm = ArmShape.parse({
  'name': 'arm',
  'steps': [
    {'xyz': [0.010, 0.0, 0.105], 'joint': 'arm_joint_1', 'axis': [0.0, 0.0, 1.0]},
    {'xyz': [0.0, 0.0, 0.0365], 'joint': 'arm_joint_2', 'axis': [0.0, 1.0, 0.0]},
    {'xyz': [0.0, 0.0, 0.0515], 'joint': 'arm_joint_3', 'axis': [0.0, 1.0, 0.0]},
    {'xyz': [0.0125, 0.0012, 0.06745]},
  ],
  'gripper_joint': 'arm_joint_4',
  'gripper_open': math.pi / 2,
  'gripper_closed': -math.pi / 2,
  'keep_out': [{'min': [-0.06, -0.08, 0.0], 'max': [0.067, 0.08, 0.095]}],
})!;

Map<String, dynamic> jointInfo(Map cfg) {
  final joints = _map(_map(cfg['servos'])['joints']);
  return {
    'enabled': _map(cfg['modes'])['servos'] == true,
    'joints': [
      for (final e in joints.entries)
        {
          'name': e.key,
          'type': 'revolute',
          'min': _rad(e.value['min_angle'] ?? -90),
          'max': _rad(e.value['max_angle'] ?? 90),
          if (e.value['init_angle'] != null) ...{'has_home': true, 'home': _rad(e.value['init_angle'])},
          'enabled': e.value['enabled'] ?? true,
          'reads_position': e.value['reads_position'] ?? false,
        }
    ],
    if (smaboArm.joints.every(joints.containsKey)) 'arms': [smaboArm.toJson()],
  };
}

Map<String, dynamic> mobileInfo(Map cfg) {
  final modes = _map(cfg['modes']), dc = _map(cfg['dc']);
  return {
    'enabled': modes['encoder_drive'] == true || modes['dc_drive'] == true,
    'measured': modes['encoder_drive'] == true,
    if (modes['encoder_drive'] == true) 'wheel_joints': ['left_wheel_joint', 'right_wheel_joint'],
    for (final k in const ['max_linear', 'max_angular', 'wheel_separation', 'wheel_radius'])
      if (dc[k] != null) k: dc[k],
  };
}

Map<String, dynamic> sensorInfo(Map cfg) => {
      'sensors': [
        if (_map(cfg['modes'])['lidar'] == true) {'name': _map(cfg['lidar'])['frame_id'], 'x': 0, 'y': 0, 'yaw': 0},
        for (final e in _map(cfg['sensors']).entries) {'name': e.key, 'x': e.value['x'] ?? 0},
      ]
    };

/// [c] says what it is, as a microcontroller with the settings [cfg] does.
void describe(TestWs c, Map cfg) {
  c.send(pub('/joint_info', jointInfo(cfg)));
  c.send(pub('/mobile_robot_info', mobileInfo(cfg)));
  c.send(pub('/sensor_info', sensorInfo(cfg)));
}
