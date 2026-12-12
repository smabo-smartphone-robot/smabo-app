import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../services/speech_service.dart';
import '../../state/app_state.dart';
import '../../core/i18n/i18n.dart';

/// Slim top overlay: the hub (on this phone: who is connected to it; on a PC:
/// the link to it) and a voice indicator.
class StatusBar extends StatelessWidget {
  const StatusBar({super.key});

  @override
  Widget build(BuildContext context) {
    final state = context.watch<AppState>();
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      child: Row(
        children: [
          _HubBadge(state: state),
          if (state.protocolWarning != null) ...[
            const SizedBox(width: 8),
            Tooltip(
              message: state.protocolWarning!,
              child: Row(children: [
                const Icon(Icons.warning_amber_rounded, color: Colors.amber, size: 16),
                const SizedBox(width: 2),
                Text(tr('Protocol mismatch'),
                    style: const TextStyle(color: Colors.amber, fontSize: 12)),
              ]),
            ),
          ],
          const Spacer(),
          _VoiceIndicator(voiceState: state.voiceState),
        ],
      ),
    );
  }
}

/// The devices connected to the hub on this phone: the ESP32 always,
/// a program outside the phone only while one is connected. If the hub could not start, says so.
class _HubBadge extends StatelessWidget {
  const _HubBadge({required this.state});
  final AppState state;

  @override
  Widget build(BuildContext context) {
    final hub = state.hub;
    if (!hub.running) {
      return _Lamp(on: false, error: true, label: tr('Not accepting connections'));
    }
    final esp32 = hub.count('esp32') > 0;
    return Row(
      children: [
        _Lamp(on: esp32, label: esp32 ? tr('ESP32 connected') : tr('ESP32 not connected')),
        if (hub.count('ext') > 0) ...[
          const SizedBox(width: 12),
          _Lamp(on: true, label: tr('External program connected')),
        ],
      ],
    );
  }
}

class _Lamp extends StatelessWidget {
  const _Lamp({required this.on, required this.label, this.error = false});
  final bool on;
  final bool error;
  final String label;

  @override
  Widget build(BuildContext context) {
    final color = error
        ? Colors.redAccent
        : on
            ? Colors.greenAccent
            : Colors.white24;
    return Row(
      children: [
        Container(
          width: 10,
          height: 10,
          decoration: BoxDecoration(color: color, shape: BoxShape.circle),
        ),
        const SizedBox(width: 4),
        Text(label, style: const TextStyle(color: Colors.white54, fontSize: 12)),
      ],
    );
  }
}

class _VoiceIndicator extends StatelessWidget {
  const _VoiceIndicator({required this.voiceState});
  final VoiceState voiceState;

  @override
  Widget build(BuildContext context) {
    IconData icon = Icons.mic_off;
    Color color = Colors.white24;
    switch (voiceState) {
      case VoiceState.recognizing:
        icon = Icons.mic;
        color = Colors.cyanAccent;
        break;
      case VoiceState.listeningForWake:
        icon = Icons.hearing;
        color = Colors.white54;
        break;
      case VoiceState.idle:
        icon = Icons.mic_off;
        color = Colors.white24;
        break;
    }
    return Icon(icon, color: color, size: 18);
  }
}
