/// The emergency stop (`/emergency_stop`, std_msgs/Bool): anyone may send true,
/// and nothing moves until someone sends false.
///
/// The server is where every command passes, so it stops them here: while it
/// is on, no `/cmd_vel`, `/joint_trajectory` or `/joint_command` is handed on,
/// from whomever, the LLM's moves end and no moving tool runs (tools.dart).
/// A stop goes to the wheels at once. The devices are told too (smabo-mcu
/// stops its motors and takes no command until it is released), and whoever
/// connects later is told what it is now.
///
/// This is a stop in software, not a safety function: it does nothing when the
/// server, the network or a device does not work. A robot that can hurt someone
/// needs a stop of its own that cuts the power.
library;

import 'conn.dart';
import 'frames.dart' as frames;
import 'llm/tools.dart';
import 'router.dart';

class EmergencyStop {
  EmergencyStop(this._router, this._tools, this.log) {
    _router.on('/emergency_stop', _set);
    for (final topic in moving) {
      _router.on(topic, (_, __, ___) => !on);
    }
    _router.keep('/emergency_stop', frames.emergencyStop(false));
  }

  /// The commands that move the robot.
  static const moving = ['/cmd_vel', '/joint_trajectory', '/joint_command'];

  final Router _router;
  final ToolExecutor _tools;
  final void Function(String) log;

  bool get on => _on;
  bool _on = false;

  bool _set(Conn c, Map<String, dynamic> msg, Map<String, dynamic> _) {
    final now = msg['data'] == true;
    if (now == _on) return false;
    _on = now;
    log('emergency stop ${now ? 'on' : 'released'} by ${c.name}');
    if (now) _tools.stopMoves(ToolReason.emergencyStop);
    _router.keep('/emergency_stop', frames.emergencyStop(now));
    if (now) _router.send('/cmd_vel', frames.stopFrame());
    return false;
  }
}
