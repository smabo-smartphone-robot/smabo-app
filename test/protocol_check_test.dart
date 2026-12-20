import 'package:flutter_test/flutter_test.dart';
import 'package:smabo/core/models/phone_config.dart' show appVersion;
import 'package:smabo/core/wire/ros_compat.dart';

void main() {
  test('hello carries the protocol number and the app version', () {
    final hello = RosProtocol.helloMsg();
    expect(hello['protocol'], RosProtocol.version);
    expect(hello['client'], 'smabo-app');
    expect(hello['version'], appVersion);
  });

  test('server info warns only when the protocol differs', () {
    Map<String, dynamic> info(Object protocol) =>
        {'protocol': protocol, 'server': 'smabo-app', 'version': '0.1.0'};
    expect(RosProtocol.serverInfoWarning(info(RosProtocol.version)), isNull);
    expect(RosProtocol.serverInfoWarning(info(RosProtocol.version + 1)), contains('protocol'));
    expect(RosProtocol.serverInfoWarning(info('x')), isNull);
    expect(RosProtocol.serverInfoWarning(const {}), isNull);
  });
}
