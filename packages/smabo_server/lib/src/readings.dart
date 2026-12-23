/// What the robot's parts tell of themselves, from any device or extension:
/// sensor values of any kind (`/sensor_values`), batteries (`/battery_state`)
/// and the state of parts (`/diagnostics`). The server hands them on as they
/// are, and keeps the latest of each here for the LLM's `get_status`.
///
/// Each value is kept by who sent it and its own name, so one sender may send
/// its values in as many messages as it likes: a message with some of them
/// leaves the others as they are. A battery is kept by its `location` (the
/// phone's is `phone`), a part's state by its `name`.
library;

import 'conn.dart';
import 'router.dart';

class Readings {
  Readings(Router router, {Duration Function()? clock}) : _clock = clock ?? _running() {
    router
      ..on('/sensor_values', (c, m, _) => _onValues(c, m))
      ..on('/battery_state', (c, m, _) => _onBattery(c, m))
      ..on('/diagnostics', (c, m, _) => _onDiagnostics(c, m))
      ..onLeave(_left);
  }

  static Duration Function() _running() {
    final w = Stopwatch()..start();
    return () => w.elapsed;
  }

  final Duration Function() _clock;

  /// Older than this, a value or a battery is not told any more.
  static const stale = Duration(minutes: 2);

  /// The most of each kept per sender: a program that sends new names all the time does not fill the memory.
  static const _most = 200;

  final Map<(Conn, String, String), (double, String, Duration)> _values = {};
  final Map<(Conn, String), (Map, Duration)> _batteries = {};
  final Map<(Conn, String), (int, String)> _problems = {};

  bool _full<K>(Map<K, Object?> m, Conn c, K key, bool Function(K) mine) =>
      !m.containsKey(key) && m.keys.where(mine).length >= _most;

  bool _onValues(Conn c, Map msg) {
    final device = msg['device'] is String && (msg['device'] as String).isNotEmpty ? msg['device'] as String : c.name;
    final values = msg['values'];
    if (values is! List) return true;
    for (final v in values) {
      if (v is! Map || v['name'] is! String || v['value'] is! num) continue;
      final key = (c, device, v['name'] as String);
      if (_full(_values, c, key, (k) => identical(k.$1, c))) continue;
      _values[key] = ((v['value'] as num).toDouble(), v['unit'] is String ? v['unit'] as String : '', _clock());
    }
    return true;
  }

  bool _onBattery(Conn c, Map msg) {
    final where = msg['location'] is String && (msg['location'] as String).isNotEmpty ? msg['location'] as String : c.name;
    final key = (c, where);
    if (!_full(_batteries, c, key, (k) => identical(k.$1, c))) _batteries[key] = (msg, _clock());
    return true;
  }

  bool _onDiagnostics(Conn c, Map msg) {
    final list = msg['status'];
    if (list is! List) return true;
    for (final s in list) {
      if (s is! Map || s['name'] is! String) continue;
      final key = (c, s['name'] as String);
      final level = s['level'] is num ? (s['level'] as num).toInt() : 0;
      if (level <= 0) {
        _problems.remove(key);
      } else if (!_full(_problems, c, key, (k) => identical(k.$1, c))) {
        _problems[key] = (level, s['message'] is String ? s['message'] as String : '');
      }
    }
    return true;
  }

  void _left(Conn c) {
    _values.removeWhere((k, _) => identical(k.$1, c));
    _batteries.removeWhere((k, _) => identical(k.$1, c));
    _problems.removeWhere((k, _) => identical(k.$1, c));
  }

  static double? _finite(Object? v) => v is num && v.isFinite ? v.toDouble() : null;
  static double _round(double v, [int places = 3]) => double.parse(v.toStringAsFixed(places));

  /// For `get_status`: what is fresh, by sender and name.
  Map<String, dynamic> inWords() {
    final now = _clock();
    final values = <String, Map<String, dynamic>>{};
    for (final MapEntry(:key, value: (v, unit, at)) in _values.entries) {
      if (now - at > stale) continue;
      (values[key.$2] ??= {})[key.$3] = {'value': _round(v), if (unit.isNotEmpty) 'unit': unit};
    }
    final batteries = <String, dynamic>{
      for (final MapEntry(:key, value: (m, at)) in _batteries.entries)
        if (now - at <= stale)
          key.$2: {
            if (_finite(m['percentage']) case final p?) 'percent': (p * 100).round(),
            if (_finite(m['voltage']) case final v?) 'voltage_v': _round(v, 2),
            if (m['power_supply_status'] == 1) 'charging': true,
          }
    };
    const levels = {1: 'warning', 2: 'error', 3: 'stale'};
    final problems = [
      for (final MapEntry(:key, value: (level, message)) in _problems.entries)
        {'part': key.$2, 'level': levels[level] ?? 'error', if (message.isNotEmpty) 'message': message}
    ];
    return {
      if (values.isNotEmpty) 'sensor_values': values,
      if (batteries.isNotEmpty) 'batteries': batteries,
      if (problems.isNotEmpty) 'problems': problems,
    };
  }
}
