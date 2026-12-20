/// The list of the robot's joints (`/joint_info`): what can be moved, and how far.
///
/// Whatever moves joints (the LLM's tools, smabo-web, smabo-ros, the phone's
/// tracking) reads this, not the settings of the device that drives them, so
/// that device can change. Units are those of `/joint_trajectory` and
/// `/joint_states`: rad (a prismatic joint: m), speeds per second.
///
/// The hub makes the list from the ESP32's `/config`; a device that sends its
/// own list (`/esp32/joint_info`) is taken at its word.
library;

import 'dart:math' as math;

import 'arm.dart';

double _rad(num deg) => deg * math.pi / 180;

/// Degrees, without the rounding error of the way to radians and back.
double _deg(double rad) => (rad * 180 / math.pi * 1e6).roundToDouble() / 1e6;

class Joint {
  const Joint(
    this.name, {
    this.revolute = true,
    required this.min,
    required this.max,
    this.home,
    this.last,
    this.maxSpeed,
    this.enabled = true,
    this.readsPosition = false,
  });

  final String name;

  /// Turns (rad); else slides (m).
  final bool revolute;
  final double min, max;

  /// Where it goes to rest, where it was last, and its speed limit, when known.
  final double? home, last, maxSpeed;

  /// Powered: false is limp, and it does not move.
  final bool enabled;

  /// `/joint_states` has where the joint really is (false: where it was told to go).
  final bool readsPosition;

  double get minDeg => _deg(min);
  double get maxDeg => _deg(max);
  double? get homeDeg => home == null ? null : _deg(home!);
  double? get lastDeg => last == null ? null : _deg(last!);

  Map<String, dynamic> toJson() => {
        'name': name,
        'type': revolute ? 'revolute' : 'prismatic',
        'min': min,
        'max': max,
        if (home != null) ...{'has_home': true, 'home': home},
        if (last != null) ...{'has_last': true, 'last': last},
        if (maxSpeed != null) 'max_speed': maxSpeed,
        'enabled': enabled,
        'reads_position': readsPosition,
      };

  /// One entry of a device's own list; null when it has no name or range.
  static Joint? parse(Object? raw) {
    if (raw is! Map) return null;
    double? n(String k) => raw[k] is num ? (raw[k] as num).toDouble() : null;
    final name = raw['name'], min = n('min'), max = n('max');
    if (name is! String || name.isEmpty || min == null || max == null || min > max) return null;
    return Joint(
      name,
      revolute: raw['type'] != 'prismatic',
      min: min,
      max: max,
      home: raw['has_home'] == true ? n('home') : null,
      last: raw['has_last'] == true ? n('last') : null,
      maxSpeed: switch (n('max_speed')) { final v? when v > 0 => v, _ => null },
      enabled: raw['enabled'] != false,
      readsPosition: raw['reads_position'] == true,
    );
  }
}

class JointList {
  const JointList(this.joints, {this.enabled = true, this.arms = const []});
  final List<Joint> joints;

  /// How the joints are put together into arms, when the device tells it.
  final List<ArmShape> arms;

  /// The joints take commands now (the ESP32: its servo function is on).
  final bool enabled;

  Map<String, dynamic> toJson() => {
        'enabled': enabled,
        'joints': [for (final j in joints) j.toJson()],
        if (arms.isNotEmpty) 'arms': [for (final a in arms) a.toJson()],
      };

  /// A device's own list; null when it is not one. Entries that cannot be used are left out.
  static JointList? parse(Map raw) {
    final js = raw['joints'];
    if (js is! List) return null;
    final arms = raw['arms'];
    return JointList(js.map(Joint.parse).whereType<Joint>().toList(),
        enabled: raw['enabled'] != false,
        arms: arms is List ? arms.map(ArmShape.parse).whereType<ArmShape>().toList() : const []);
  }

  /// Several devices' joints as one list: a name belongs to the first that has
  /// it, and a device whose joints are off is left out when another's are on.
  static JointList merge(List<JointList> lists) {
    if (lists.length == 1) return lists.single;
    final on = lists.any((l) => l.enabled);
    final out = <String, Joint>{};
    final arms = <String, ArmShape>{};
    for (final l in lists.where((l) => l.enabled == on)) {
      final mine = {for (final j in l.joints) if (out.putIfAbsent(j.name, () => j) == j) j.name};
      for (final a in l.arms) {
        if (a.joints.every(mine.contains)) arms.putIfAbsent(a.name, () => a);
      }
    }
    return JointList(out.values.toList(), enabled: on, arms: arms.values.toList());
  }

  /// From the ESP32's settings: RC servos do not report where they are; for
  /// servos that do, it adds `reads_position` when it sends its settings.
  static JointList fromEsp32(Map cfg) {
    final servos = cfg['servos'], modes = cfg['modes'];
    final js = servos is Map ? servos['joints'] : null;
    final list = [
      if (js is Map)
        for (final e in js.entries)
          if (e.key is String && e.value is Map) _servo(e.key as String, e.value as Map)
    ];
    // It does not tell the shape of its arm. With these joints, and no more, it is smabo's.
    final arm = [for (final j in list) if (j.name.startsWith('arm_joint_')) j.name]..sort();
    return JointList(list,
        enabled: modes is Map && modes['servos'] == true,
        arms: [if (arm.join() == [...ArmShape.smabo.joints, ArmShape.smabo.gripper!.joint].join()) ArmShape.smabo]);
  }

  static Joint _servo(String name, Map s) {
    double? n(String k) => s[k] is num ? _rad(s[k] as num) : null;
    final speed = n('max_speed');
    return Joint(
      name,
      min: n('min_angle') ?? _rad(-90),
      max: n('max_angle') ?? _rad(90),
      home: n('init_angle'),
      last: n('last_angle'),
      maxSpeed: speed == null || speed <= 0 ? null : speed, // 0: as fast as it can
      enabled: s['enabled'] != false,
      readsPosition: s['reads_position'] == true,
    );
  }
}
