/// Protocol check on connect: the clients' `/hello` and the hub's `/server/info`.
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
    final d = frames.msgOf(frame);
    return Hello(d['protocol'] is int ? d['protocol'] as int : null,
        frames.textOf(d, 'client'),
        frames.textOf(d, 'version'),
        frames.textOf(d, 'program'));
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
