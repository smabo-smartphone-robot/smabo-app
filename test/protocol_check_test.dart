import 'package:flutter_test/flutter_test.dart';
import 'package:smabo/core/models/phone_config.dart' show appVersion;
import 'package:smabo/core/wire/ros_compat.dart';

void main() {
  test('hello carries the protocol number and the app version', () {
    final hello = RosProtocol.helloMsg();
    expect(hello['protocol'], RosProtocol.version);
    expect(hello['client'], 'smabo-app');
    expect(hello['version'], appVersion);
    expect(RosProtocol.helloMsg(httpPort: 8081)['http_port'], 8081);
  });

  test('who reads a topic: the one that came last', () {
    client(String name, int since, List<String> reads) =>
        {'name': name, 'addr': '10.0.0.2', 'since': since, 'reads': reads};
    final msg = {
      'clients': [
        client('new', 20, ['/webrtc/offer']),
        client('old', 10, ['/webrtc/offer', '/speech/audio']),
        client('smabo-web', 30, ['/odom']),
      ]
    };
    expect(RosProtocol.readerOf('/webrtc/offer', msg), startsWith('new '));
    expect(RosProtocol.readerOf('/speech/audio', msg), startsWith('old '));
    expect(RosProtocol.readerOf('/none', msg), isNull);
    expect(RosProtocol.readerOf('/none', const {}), isNull);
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
