import 'package:flutter/material.dart';

import '../../core/models/app_settings.dart';
import '../../services/server_service.dart';
import '../../state/app_state.dart';
import '../../core/i18n/i18n.dart';

/// The server on this phone: where to open smabo-web.
class ServerTile extends StatelessWidget {
  const ServerTile({super.key, required this.state});
  final AppState state;

  @override
  Widget build(BuildContext context) {
    final server = state.server;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (server.running)
          FutureBuilder<List<String>>(
            future: ServerService.addresses(),
            builder: (context, snap) {
              final addrs = snap.data ?? const <String>[];
              final where = [
                'http://${ServerService.mdnsName}.local:${AppSettings.serverPort}/',
                if (addrs.isEmpty) tr('(no Wi-Fi address yet)'),
                for (final a in addrs) 'http://$a:${AppSettings.serverPort}/',
              ].join('\n');
              return Text(
                server.webBundled
                    ? 'smabo-web:\n$where'
                    : '${tr('smabo-web is not bundled: run tools/fetch_web.sh before building')}\n$where',
                style: Theme.of(context).textTheme.bodySmall,
              );
            },
          ),
        if (server.error != null)
          Text(tr('smabo-app cannot accept connections: {error}', {'error': server.error}), style: const TextStyle(color: Colors.redAccent)),
        const SizedBox(height: 8),
      ],
    );
  }
}
