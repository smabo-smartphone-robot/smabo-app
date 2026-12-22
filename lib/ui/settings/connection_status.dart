import 'dart:async';

import 'package:flutter/material.dart';

import '../../core/i18n/i18n.dart';
import '../../core/wire/ros_compat.dart';
import '../../state/app_state.dart';

/// What is connected to this phone, by the name it gave, one lamp per way of
/// talking: WebSocket, WebRTC (who gets the video) and REST (who has an API, and
/// smabo-web's requests to them). smabo-web and smabo-mcu are shown while they
/// are away too.
class ConnectionStatus extends StatefulWidget {
  const ConnectionStatus({super.key, required this.state, this.compact = false});
  final AppState state;

  /// One line, small, no legend: the face screen's status bar.
  final bool compact;

  /// REST is one request at a time, not a lasting connection: smabo-web
  /// counts as using it this long after its last request.
  static const restRecent = Duration(seconds: 60);

  @override
  State<ConnectionStatus> createState() => _ConnectionStatusState();
}

enum _Lamp { on, off, failed }

class _ConnectionStatusState extends State<ConnectionStatus> {
  // the REST lamps go out by time, without a change to notify
  late final Timer _tick = Timer.periodic(const Duration(seconds: 5), (_) {
    if (mounted) setState(() {});
  });

  @override
  void initState() {
    super.initState();
    _tick;
  }

  @override
  void dispose() {
    _tick.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final server = widget.state.server;
    final rtc = widget.state.webrtc;
    final now = DateTime.now();

    // smabo-web's REST: a request to any device lately
    final others = [for (final c in server.clients) if (c.name != RosProtocol.clientName) c];
    final names = {'smabo-web', 'smabo-mcu', ...others.map((c) => c.name)};
    final webRest = [RosProtocol.clientName, ...names].any((n) {
      final last = server.restLast(n);
      return last != null && now.difference(last.$1) < ConnectionStatus.restRecent;
    });
    _Lamp lamp(bool on) => on ? _Lamp.on : _Lamp.off;

    // (name, lamp, how many are connected — shown when known and not zero)
    List<(String, _Lamp, int?)> lampsOf(String name) {
      final mine = others.where((c) => c.name == name);
      final ws = ('WebSocket', lamp(mine.isNotEmpty), mine.length);
      if (name == 'smabo-web') {
        return [ws, ('WebRTC', lamp(rtc.webVideoConnected), rtc.webVideoCount), ('REST', lamp(webRest), null)];
      }
      final rest = mine.any((c) => c.rest);
      return [
        ws,
        if (mine.any((c) => c.reads.contains('/webrtc/offer'))) ('WebRTC', lamp(rtc.extVideoConnected), null),
        // it has an API, and the last request it got was answered
        if (rest || name == 'smabo-mcu')
          ('REST', rest && server.restLast(name)?.$2 == false ? _Lamp.failed : lamp(rest), null),
      ];
    }

    final groups = [for (final n in names) (n, lampsOf(n))];

    if (widget.compact) {
      const small = TextStyle(color: Colors.white54, fontSize: 12);
      // each device in its own outlined box, so where one ends is clear; all
      // on one line (shrunk to fit when the screen is narrow)
      return FittedBox(
        fit: BoxFit.scaleDown,
        alignment: Alignment.centerLeft,
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          for (final (i, (who, lamps)) in groups.indexed) ...[
            if (i > 0) const SizedBox(width: 8),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
              decoration: BoxDecoration(
                border: Border.all(color: Colors.white24),
                borderRadius: BorderRadius.circular(8),
              ),
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                Text(who, style: small.copyWith(color: Colors.white70, fontWeight: FontWeight.bold)),
                for (final (name, l, n) in lamps) ...[
                  const SizedBox(width: 8),
                  _lamp(name, l, n, style: small),
                ],
              ]),
            ),
          ],
        ]),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (final (i, (who, lamps)) in groups.indexed) ...[
          if (i > 0) const Divider(height: 1, color: Colors.white12),
          _row(who, lamps),
        ],
        const SizedBox(height: 4),
        Text(
          '${tr('Green: connected')}\n${tr('Red: no answer')}',
          style: Theme.of(context).textTheme.bodySmall,
        ),
        const SizedBox(height: 8),
      ],
    );
  }

  Widget _row(String who, List<(String, _Lamp, int?)> lamps) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Row(
          children: [
            SizedBox(width: 150, child: Text(who, style: const TextStyle(fontWeight: FontWeight.bold))),
            Expanded(
              child: Wrap(
                spacing: 14,
                runSpacing: 4,
                children: [for (final (name, l, n) in lamps) _lamp(name, l, n)],
              ),
            ),
          ],
        ),
      );

  Widget _lamp(String name, _Lamp l, int? n, {TextStyle style = const TextStyle(fontSize: 13)}) {
    final color = switch (l) {
      _Lamp.on => Colors.greenAccent,
      _Lamp.off => Colors.white24,
      _Lamp.failed => Colors.redAccent,
    };
    final what = switch (l) {
      _Lamp.on => tr('connected'),
      _Lamp.off => tr('not connected'),
      _Lamp.failed => tr('no answer'),
    };
    return Semantics(
      label: '$name: $what${n != null && n > 0 ? ' ($n)' : ''}',
      excludeSemantics: true,
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        Container(
          width: 10,
          height: 10,
          decoration: BoxDecoration(color: color, shape: BoxShape.circle),
        ),
        const SizedBox(width: 5),
        Text(n != null && n > 0 ? '$name ×$n' : name, style: style),
      ]),
    );
  }
}
