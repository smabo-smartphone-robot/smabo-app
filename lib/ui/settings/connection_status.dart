import 'dart:async';

import 'package:flutter/material.dart';

import '../../core/i18n/i18n.dart';
import '../../state/app_state.dart';

/// What is connected to this phone, one lamp per way of talking:
/// smabo-web (WebSocket, WebRTC video, REST through the hub), smabo-esp32
/// (WebSocket, REST) and an extension such as smabo-ros (WebSocket, WebRTC).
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
    final hub = widget.state.hub;
    final rtc = widget.state.webrtc;
    final now = DateTime.now();

    // smabo-web's REST: a request (to the phone or the ESP32) lately
    final lastWeb = [hub.restLast('app'), hub.restLast('esp32')]
        .whereType<(DateTime, bool)>()
        .map((e) => e.$1)
        .fold<DateTime?>(null, (a, b) => a == null || b.isAfter(a) ? b : a);
    final webRest = lastWeb != null && now.difference(lastWeb) < ConnectionStatus.restRecent;

    // the ESP32's REST: its address is known, and the last request it got answered
    final espLast = hub.restLast('esp32');
    final espRest = hub.deviceUrl('esp32') == null
        ? _Lamp.off
        : (espLast != null && !espLast.$2 ? _Lamp.failed : _Lamp.on);

    // (name, lamp, how many are connected — shown when known and not zero)
    (String, _Lamp, int?) ws(String role) =>
        ('WebSocket', hub.count(role) > 0 ? _Lamp.on : _Lamp.off, hub.count(role));
    _Lamp lamp(bool on) => on ? _Lamp.on : _Lamp.off;

    final groups = <(String, List<(String, _Lamp, int?)>)>[
      ('smabo-web', [
        ws('web'),
        ('WebRTC', lamp(rtc.webVideoConnected), rtc.webVideoCount),
        ('REST', lamp(webRest), null),
      ]),
      ('smabo-esp32', [
        ws('esp32'),
        ('REST', espRest, null),
      ]),
      (widget.compact ? tr('Extension') : tr('Extension (smabo-ros etc.)'), [
        ws('ext'),
        ('WebRTC', lamp(rtc.extVideoConnected), null),
      ]),
    ];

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
