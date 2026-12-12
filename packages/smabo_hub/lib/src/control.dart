/// Who may drive: one browser at a time (port of the earlier Python server's control.py).
///
/// Several browsers can watch, but only the holder sends `/cmd_vel` and
/// `/servo/command`. The first browser that sends one gets control; others
/// see who drives and may take over (`{"op": "control", "action": "claim"}`).
/// A zero `/cmd_vel` always goes through. Pure logic: connections are any objects.
library;

import 'dart:convert';

const controlTopics = {'/cmd_vel', '/servo/command'};

/// A `/cmd_vel` with every speed zero (allowed from any browser).
bool isStop(Map<String, dynamic> frame) {
  if (frame['topic'] != '/cmd_vel') return false;
  final msg = frame['msg'];
  if (msg is! Map) return false;
  for (final part in ['linear', 'angular']) {
    final v = msg[part];
    if (v == null) continue;
    if (v is! Map) return false;
    for (final axis in ['x', 'y', 'z']) {
      final a = v[axis];
      if (a == null) continue;
      if (a is! num) return false;
      if (a != 0) return false;
    }
  }
  return true;
}

class Control {
  Object? holder;
  String holderName = '';

  /// Take control (also from another holder). True when the holder changed.
  bool claim(Object conn, String name) {
    if (identical(holder, conn)) return false;
    holder = conn;
    holderName = name;
    return true;
  }

  /// Let go, if [conn] holds control. True when the holder changed.
  bool release(Object conn) {
    if (!identical(holder, conn)) return false;
    holder = null;
    holderName = '';
    return true;
  }

  /// May [conn] send a drive / arm command? `(allowed, holder changed)`.
  (bool, bool) allow(Object conn, String name) {
    if (holder == null) {
      claim(conn, name);
      return (true, true);
    }
    return (identical(holder, conn), false);
  }

  /// The `control` notice for one browser.
  String notice(Object conn) => jsonEncode({
        'op': 'notice',
        'event': 'control',
        'holder': holder != null ? holderName : null,
        'you': holder != null && identical(holder, conn),
      });
}
