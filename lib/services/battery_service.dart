import 'dart:async';

import 'package:battery_plus/battery_plus.dart';

/// The location the phone's battery is told by in `/battery_state`; other
/// devices tell theirs by names of their own (e.g. `base`).
const phoneBatteryLocation = 'phone';

/// sensor_msgs/BatteryState power_supply_status values.
class PowerSupplyStatus {
  static const unknown = 0, charging = 1, discharging = 2, notCharging = 3, full = 4;
}

/// `/battery_state` for the phone: [level] in percent (0–100), [state] from battery_plus.
/// The voltage is not known on a phone, so it is left out.
Map<String, dynamic> phoneBatteryMsg(int level, BatteryState state) => {
      'percentage': level.clamp(0, 100) / 100,
      'power_supply_status': switch (state) {
        BatteryState.charging => PowerSupplyStatus.charging,
        BatteryState.discharging => PowerSupplyStatus.discharging,
        BatteryState.connectedNotCharging => PowerSupplyStatus.notCharging,
        BatteryState.full => PowerSupplyStatus.full,
        BatteryState.unknown => PowerSupplyStatus.unknown,
      },
      'present': true,
      'location': phoneBatteryLocation,
    };

/// Tells the phone's battery on `/battery_state`: on [announce] (each connect),
/// every minute, and when charging starts or stops.
class BatteryService {
  BatteryService(this._publish, {Battery? battery}) : _battery = battery ?? Battery();

  final void Function(String topic, Map<String, dynamic> msg) _publish;
  final Battery _battery;
  Timer? _timer;
  StreamSubscription<BatteryState>? _changes;
  bool _broken = false;

  static const every = Duration(minutes: 1);

  /// Send it now, and from then on every minute and on a change.
  void announce() {
    if (_broken) return;
    _timer ??= Timer.periodic(every, (_) => _send());
    _changes ??= _battery.onBatteryStateChanged.listen((s) => _send(s), onError: (_) {});
    _send();
  }

  Future<void> _send([BatteryState? known]) async {
    try {
      final level = await _battery.batteryLevel;
      final state = known ?? await _battery.batteryState;
      _publish('/battery_state', phoneBatteryMsg(level, state));
    } catch (_) {
      // no battery to read here (a desktop, a test): stop asking
      _broken = true;
      dispose();
    }
  }

  void dispose() {
    _timer?.cancel();
    _timer = null;
    _changes?.cancel();
    _changes = null;
  }
}
