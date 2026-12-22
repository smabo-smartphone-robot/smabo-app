import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../services/speech_service.dart';
import '../../state/app_state.dart';
import '../../core/i18n/i18n.dart';
import '../settings/connection_status.dart';

/// Slim top overlay: the server (on this phone: who is connected to it; on a PC:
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
          Flexible(child: _ServerBadge(state: state)),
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

/// What is connected to the server on this phone (smabo-web, smabo-mcu, an
/// extension), one lamp per way of talking. If the server could not start, says so.
class _ServerBadge extends StatelessWidget {
  const _ServerBadge({required this.state});
  final AppState state;

  @override
  Widget build(BuildContext context) {
    final server = state.server;
    if (!server.running) {
      return _Lamp(on: false, error: true, label: tr('Not accepting connections'));
    }
    // the same lamps as the settings' Connections, on one line
    return ConnectionStatus(state: state, compact: true);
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
