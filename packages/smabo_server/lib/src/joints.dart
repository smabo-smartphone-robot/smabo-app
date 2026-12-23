/// The list of the robot's joints (`/joint_info`): what can be moved, and how far.
///
/// Whatever moves joints (the LLM's tools, smabo-web, smabo-ros, the phone's
/// tracking) reads this, not the settings of the device that drives them, so
/// that device can change. Units are those of `/joint_trajectory` and
/// `/joint_states`: rad (a prismatic joint: m), speeds per second.
///
/// Each device that moves joints sends its own; the server makes one list of them.
library;

import 'dart:math' as math;

import 'arm.dart';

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
    this.continuous = false,
    this.velocity = false,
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

  /// Turns round and round: no [min] and [max] (both 0).
  final bool continuous;

  /// Moved by its speed (`/joint_command`), not to a position (`/joint_trajectory`).
  final bool velocity;

  double get minDeg => _deg(min);
  double get maxDeg => _deg(max);
  double? get homeDeg => home == null ? null : _deg(home!);
  double? get lastDeg => last == null ? null : _deg(last!);

  Map<String, dynamic> toJson() => {
        'name': name,
        'type': continuous ? 'continuous' : (revolute ? 'revolute' : 'prismatic'),
        if (velocity) 'command': 'velocity',
        if (!continuous) ...{'min': min, 'max': max},
        if (home != null) ...{'has_home': true, 'home': home},
        if (last != null) ...{'has_last': true, 'last': last},
        if (maxSpeed != null) 'max_speed': maxSpeed,
        'enabled': enabled,
        'reads_position': readsPosition,
      };

  /// One entry of a device's own list; null when it has no name, or no range
  /// (a continuous joint has none).
  static Joint? parse(Object? raw) {
    if (raw is! Map) return null;
    double? n(String k) => switch (raw[k]) { final num v when v.abs() <= 1000 => v.toDouble(), _ => null };
    final continuous = raw['type'] == 'continuous';
    final name = raw['name'], min = continuous ? 0.0 : n('min'), max = continuous ? 0.0 : n('max');
    if (name is! String || name.isEmpty || min == null || max == null || min > max) return null;
    return Joint(
      name,
      revolute: raw['type'] != 'prismatic',
      continuous: continuous,
      velocity: raw['command'] == 'velocity',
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

  /// The joints take commands now (they are not all turned off).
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
}
