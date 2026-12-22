import '../models/app_settings.dart';
import '../wire/ws_client.dart';

/// Owns the WebSocket connection to the server, smabo_server inside this app
/// ([AppSettings.serverUrl], 127.0.0.1). It speaks the server's rosbridge
/// v2.0 JSON subset, like smabo-mcu and the browsers.
class ConnectionManager {
  ConnectionManager() : server = WsClient(label: 'Server');

  final WsClient server;

  void applySettings(AppSettings settings) {
    server.connect(settings.serverUrl);
  }

  void dispose() {
    server.dispose();
  }
}
