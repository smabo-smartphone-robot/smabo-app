/// Protocol check on connect: the clients' `/hello` and the hub's `/server/info`
/// (port of the earlier Python server's hello.py; the hub answers on the same topic, so
/// clients need not know whether a PC server or the phone hub answers).
library;

import 'dart:convert';

import 'frames.dart' as frames;
import 'protocol.g.dart';

class Hello {
  Hello(this.protocol, this.client, this.version, [this.program]);
  final int? protocol;
  final String? client;
  final String? version;

  /// The same in both connections of a program that is a device and an extension.
  final String? program;

  factory Hello.parse(Map<String, dynamic> frame) {
    final d = frames.dataJson(frame);
    return Hello(d['protocol'] is int ? d['protocol'] as int : null,
        d['client'] is String ? d['client'] as String : null,
        d['version'] is String ? d['version'] as String : null,
        d['program'] is String ? d['program'] as String : null);
  }

  bool get compatible => protocol == HubTables.version;

  /// Notice for smabo-web: which client said hello, and whether it matches.
  String notice(String role) => jsonEncode({
        'op': 'notice',
        'source': role,
        'event': 'hello',
        'client': client,
        'version': version,
        'protocol': protocol,
        'expected': HubTables.version,
        'ok': compatible,
      });
}
