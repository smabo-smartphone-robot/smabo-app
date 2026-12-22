/// The people who drive by hand: one operating screen at a time.
///
/// A screen says so itself after connecting (`{"op": "control", "action":
/// "join"}`; smabo-web does). From then on the rules of control.dart hold for
/// it: the first that drives gets control, the others see who has it and may
/// take over (`claim`). Its hand on the controls also ends what the LLM is
/// doing. A program that did not join is not held by this, and does not hold
/// anyone.
library;

import 'control.dart';
import 'conn.dart';
import 'frames.dart' as frames;
import 'llm/tools.dart';
import 'router.dart';

class Operators {
  Operators(this._router, this._tools, this.log) {
    for (final topic in controlTopics) {
      _router.on(topic, (c, _, frame) => _command(c, topic, frame));
    }
    _router.on('/webrtc/preview', _preview);
    _router
      ..onLeave(_left)
      ..stays = _screens.containsKey;
  }

  final Router _router;
  final ToolExecutor _tools;
  final void Function(String) log;
  final control = Control();

  /// The operating screens, each with the name the others see.
  final Map<Conn, String> _screens = {};
  int _count = 0;

  /// Someone drives by hand.
  bool get driving => control.holder != null;

  /// `{"op": "control", "action": "join" | "claim" | "release"}`
  void onControl(Conn c, Map<String, dynamic> frame) {
    final action = frame['action'];
    if (action == 'join') {
      _screens.putIfAbsent(c, () => 'browser ${++_count}');
      c.send(control.notice(c));
      return;
    }
    final name = _screens[c];
    if (name == null) return;
    final hadHolder = driving;
    final bool changed;
    if (action == 'claim') {
      changed = control.claim(c, name);
    } else if (action == 'release') {
      changed = control.release(c);
    } else {
      return;
    }
    if (changed) {
      log('control: $name ${action == 'claim' ? 'drives' : 'let go'}');
      _changed(stop: hadHolder);
    } else {
      c.send(control.notice(c));
    }
  }

  /// `/cmd_vel` or `/joint_trajectory` from [c]; false: it may not.
  bool _command(Conn c, String topic, Map<String, dynamic> frame) {
    final name = _screens[c];
    if (name == null) {
      // another program commands the motors the server's own moving tool is using: that tool ends
      final m = _tools.motion;
      if (topic == '/cmd_vel' ? m.driving : m.movingServo) m.abort(ToolReason.otherDriver);
      return true;
    }
    if (!isStop(frame)) {
      final (allowed, changed) = control.allow(c, name);
      if (changed) _changed(stop: false); // nobody was driving
      if (!allowed) return false; // another screen drives
    }
    if (_tools.moving != null) {
      // a hand on the controls (also a stop) ends what the LLM is doing
      _tools.stopMoves(isStop(frame) ? ToolReason.stopped : ToolReason.drivenFromBrowser);
    }
    return true;
  }

  /// The holder changed: stop the robot (when someone was driving), tell every screen.
  void _changed({required bool stop}) {
    if (stop) _router.send('/cmd_vel', frames.stopFrame());
    for (final c in _screens.keys) {
      c.send(control.notice(c));
    }
  }

  /// [text] to every operating screen, e.g. a notice.
  void tell(String text) {
    for (final c in _screens.keys) {
      c.send(text);
    }
  }

  // ── the camera preview ──────────────────────────────────────────────────
  final Map<Conn, Set<String>> _previews = {};

  bool _preview(Conn c, Map<String, dynamic> msg, Map<String, dynamic> _) {
    if (msg['peer'] case final String peer) {
      final mine = _previews[c] ??= {};
      msg['enabled'] == true ? mine.add(peer) : mine.remove(peer);
    }
    return true;
  }

  void _left(Conn c) {
    // the camera stops sending to a closed screen
    for (final peer in _previews.remove(c) ?? const <String>{}) {
      _router.send('/webrtc/preview', frames.pub('/webrtc/preview', {'enabled': false, 'peer': peer}));
    }
    _screens.remove(c);
    if (control.release(c)) _changed(stop: true);
  }
}
