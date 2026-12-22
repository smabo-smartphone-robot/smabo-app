// A minimal mDNS responder: answers "<name>.local" with this machine's IPv4
// address, so smabo-mcu and browsers can find the server by name instead of an
// address that DHCP may change. Only A queries for that one name are answered.
import 'dart:io';
import 'dart:typed_data';

class MdnsResponder {
  MdnsResponder(this.name, {void Function(String)? log}) : _log = log ?? ((_) {});

  /// Host name without ".local", e.g. "smabo-app".
  final String name;
  final void Function(String) _log;

  static final _group = InternetAddress('224.0.0.251');
  static const _port = 5353;

  RawDatagramSocket? _socket;
  List<InternetAddress> _addrs = [];

  String get host => '$name.local';

  Future<void> start() async {
    _addrs = await _ipv4Addresses();
    final s = await RawDatagramSocket.bind(InternetAddress.anyIPv4, _port,
        reuseAddress: true, reusePort: !Platform.isWindows);
    s.multicastLoopback = false;
    for (final i in await NetworkInterface.list(type: InternetAddressType.IPv4)) {
      if (i.addresses.every((a) => a.isLoopback)) continue;
      try {
        s.joinMulticast(_group, i);
      } catch (_) {
        // an interface without multicast (e.g. cellular)
      }
    }
    s.listen((e) {
      if (e != RawSocketEvent.read) return;
      final d = s.receive();
      if (d != null) _onPacket(d);
    });
    _socket = s;
    _log('mdns: answering $host (${_addrs.map((a) => a.address).join(', ')})');
    // Announce, as RFC 6762 §8.3 suggests (twice, one second apart)
    _announce();
    Future.delayed(const Duration(seconds: 1), _announce);
  }

  void stop() {
    _socket?.close();
    _socket = null;
  }

  void _announce() {
    for (final a in _addrs) {
      _socket?.send(_answer(0, a), _group, _port);
    }
  }

  void _onPacket(Datagram d) {
    final q = parseQuestions(d.data);
    if (q == null) return;
    final (id, questions) = q;
    final wanted = questions.where((x) =>
        x.$1.toLowerCase() == host.toLowerCase() && (x.$2 == 1 || x.$2 == 255));
    if (wanted.isEmpty) return;
    final addr = pickAddress(_addrs, d.address);
    if (addr == null) return;
    final unicast = d.port != _port || wanted.any((x) => x.$3);
    if (unicast) {
      // a one-shot (legacy) query, or one asking for a unicast reply
      _socket?.send(_answer(d.port != _port ? id : 0, addr), d.address, d.port);
    } else {
      _socket?.send(_answer(0, addr), _group, _port);
    }
  }

  Uint8List _answer(int id, InternetAddress a) => buildAnswer(id, host, a);

  static Future<List<InternetAddress>> _ipv4Addresses() async => [
        for (final i in await NetworkInterface.list(type: InternetAddressType.IPv4))
          for (final a in i.addresses)
            if (!a.isLoopback) a
      ];
}

/// The address on the asker's /24, else the first one.
InternetAddress? pickAddress(List<InternetAddress> mine, InternetAddress from) {
  if (mine.isEmpty) return null;
  final f = from.rawAddress;
  for (final a in mine) {
    final r = a.rawAddress;
    if (r.length == 4 && f.length == 4 && r[0] == f[0] && r[1] == f[1] && r[2] == f[2]) return a;
  }
  return mine.first;
}

/// A query's id and questions (name, type, unicast-response bit); null for a
/// response or a packet that does not parse.
(int, List<(String, int, bool)>)? parseQuestions(Uint8List p) {
  try {
    if (p.length < 12) return null;
    final b = ByteData.sublistView(p);
    final id = b.getUint16(0);
    if (b.getUint16(2) & 0x8000 != 0) return null; // a response
    final qd = b.getUint16(4);
    var o = 12;
    final out = <(String, int, bool)>[];
    for (var i = 0; i < qd; i++) {
      final (n, next) = _readName(p, o);
      o = next;
      final type = b.getUint16(o);
      final cls = b.getUint16(o + 2);
      o += 4;
      out.add((n, type, cls & 0x8000 != 0));
    }
    return (id, out);
  } catch (_) {
    return null;
  }
}

(String, int) _readName(Uint8List p, int o) {
  final labels = <String>[];
  int? end;
  var guard = 0;
  while (true) {
    if (++guard > 64) throw const FormatException('name loop');
    final len = p[o];
    if (len == 0) {
      o += 1;
      break;
    }
    if (len & 0xC0 == 0xC0) {
      end ??= o + 2;
      o = ((len & 0x3F) << 8) | p[o + 1];
      continue;
    }
    labels.add(String.fromCharCodes(p.sublist(o + 1, o + 1 + len)));
    o += 1 + len;
  }
  return (labels.join('.'), end ?? o);
}

/// An authoritative response with one A record (cache-flush, TTL 120 s).
Uint8List buildAnswer(int id, String host, InternetAddress a) {
  final out = BytesBuilder();
  final h = ByteData(12)
    ..setUint16(0, id)
    ..setUint16(2, 0x8400)
    ..setUint16(6, 1);
  out.add(h.buffer.asUint8List());
  for (final l in host.split('.')) {
    out.addByte(l.length);
    out.add(l.codeUnits);
  }
  out.addByte(0);
  final r = ByteData(10)
    ..setUint16(0, 1) // A
    ..setUint16(2, 0x8001) // IN, cache flush
    ..setUint32(4, 120)
    ..setUint16(8, 4);
  out.add(r.buffer.asUint8List());
  out.add(a.rawAddress);
  return out.toBytes();
}
