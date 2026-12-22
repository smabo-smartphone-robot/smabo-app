/// Run the smabo server on a PC (development, smabo-sim, or a robot without a phone app).
///
///   dart run smabo_server [--port 9090] [--host 0.0.0.0] [--web <smabo-web/dist or smabo-web-x.y.z.zip>] [--no-odom]
///                      [--llm-config <file.json>]
///
/// --no-odom: do not work out /odom from /wheel_vels (as the app's "Compute odometry" off).
/// --llm-config: where the LLM settings (smabo-web's Config tab, POST /llm/config)
///   and the server's others (speech, tools) are kept; made readable by its owner only, as it holds the API key.
///   Without it the settings last until the server stops.
library;

import 'dart:io';

import 'package:smabo_server/smabo_server.dart';

Future<void> main(List<String> args) async {
  String? opt(String name) {
    final i = args.indexOf(name);
    return i >= 0 && i + 1 < args.length ? args[i + 1] : null;
  }

  if (args.contains('-h') || args.contains('--help')) {
    stdout.writeln('usage: dart run smabo_server [--port 9090] [--host 0.0.0.0] [--web DIR|ZIP] [--no-odom] '
        '[--llm-config FILE]');
    return;
  }
  final port = int.parse(opt('--port') ?? '9090');
  final host = opt('--host') ?? '0.0.0.0';
  final server = Server(web: opt('--web') == null ? null : WebFiles.open(opt('--web')!));
  server.odomEnabled = !args.contains('--no-odom');
  final llmConfig = opt('--llm-config');
  if (llmConfig != null) await server.llm.useStore(FileLlmConfigStore(llmConfig));
  await server.start(address: host, port: port);
  ProcessSignal.sigint.watch().listen((_) async {
    await server.stop();
    exit(0);
  });
}
