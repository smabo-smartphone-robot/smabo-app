import 'package:battery_plus/battery_plus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:smabo/services/battery_service.dart';

void main() {
  test("the phone's battery is told apart by its location, with ROS's charging states", () {
    expect(phoneBatteryMsg(81, BatteryState.charging),
        {'percentage': 0.81, 'power_supply_status': 1, 'present': true, 'location': 'phone'});
    expect(phoneBatteryMsg(30, BatteryState.discharging)['power_supply_status'], PowerSupplyStatus.discharging);
    expect(phoneBatteryMsg(100, BatteryState.full)['power_supply_status'], PowerSupplyStatus.full);
    expect(phoneBatteryMsg(50, BatteryState.connectedNotCharging)['power_supply_status'], PowerSupplyStatus.notCharging);
    expect(phoneBatteryMsg(120, BatteryState.unknown)['percentage'], 1.0);
  });
}
