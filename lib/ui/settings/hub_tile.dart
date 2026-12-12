import 'package:flutter/material.dart';

import '../../core/models/app_settings.dart';
import '../../services/hub_service.dart';
import '../../state/app_state.dart';
import '../../core/i18n/i18n.dart';

/// The hub on this phone: where to open smabo-web.
class HubTile extends StatelessWidget {
  const HubTile({super.key, required this.state});
  final AppState state;

  @override
  Widget build(BuildContext context) {
    final hub = state.hub;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (hub.running)
          FutureBuilder<List<String>>(
            future: HubService.addresses(),
            builder: (context, snap) {
              final addrs = snap.data ?? const <String>[];
              final where = [
                'http://${HubService.mdnsName}.local:${AppSettings.hubPort}/',
                if (addrs.isEmpty) tr('(no Wi-Fi address yet)'),
                for (final a in addrs) 'http://$a:${AppSettings.hubPort}/',
              ].join('\n');
              return Text(
                hub.webBundled
                    ? 'smabo-web:\n$where'
                    : '${tr('smabo-web is not bundled: run tools/fetch_web.sh before building')}\n$where',
                style: Theme.of(context).textTheme.bodySmall,
              );
            },
          ),
        if (hub.error != null)
          Text(tr('smabo-app cannot accept connections: {error}', {'error': hub.error}), style: const TextStyle(color: Colors.redAccent)),
        const SizedBox(height: 8),
      ],
    );
  }
}
