/// What the hub's settings APIs (`/llm/...`, `/speech/config`, `/tools/config`) share.
library;

import 'dart:convert';
import 'dart:io';

/// A browser page from anywhere may call it (smabo-web need not come from the hub).
void allowAnyOrigin(HttpRequest req) => const {
      'Access-Control-Allow-Origin': '*',
      'Access-Control-Allow-Methods': 'GET, POST, PATCH, DELETE, OPTIONS',
      'Access-Control-Allow-Headers': 'Content-Type',
    }.forEach(req.response.headers.set);

/// The body as a JSON object, or null when it is not one.
Future<Map<String, dynamic>?> readJson(HttpRequest req) async {
  try {
    final j = jsonDecode(await utf8.decodeStream(req));
    return j is Map ? j.cast<String, dynamic>() : null;
  } on FormatException {
    return null;
  }
}

Future<bool> sendJson(HttpRequest req, int status, Object body) async {
  req.response.statusCode = status;
  req.response.headers.contentType = ContentType.json;
  req.response.add(utf8.encode(jsonEncode(body)));
  await req.response.close();
  return true;
}

/// Answer [req] when it is for the settings at [path] (GET: the settings, POST: a
/// patch, which [change] applies and saves or refuses with a message); false otherwise.
Future<bool> settingsApi(HttpRequest req, String path, Map<String, dynamic> Function() settings,
    Future<String?> Function(Map<String, dynamic>) change) async {
  if (req.uri.path != path || req.method == 'OPTIONS') return false; // the gateway answers preflights
  allowAnyOrigin(req);
  switch (req.method) {
    case 'GET':
      return sendJson(req, 200, settings());
    case 'POST':
      final body = await readJson(req);
      if (body == null) return sendJson(req, 400, {'error': 'bad_json', 'message': 'The body must be a JSON object'});
      final err = await change(body);
      if (err != null) return sendJson(req, 400, {'error': 'bad_value', 'message': err});
      return sendJson(req, 200, settings());
    default:
      return sendJson(req, 405, {'error': 'bad_method', 'message': 'GET or POST'});
  }
}

/// A key's last 4 characters, to tell which key is set (as OpenAI's and
/// others' dashboards show). Empty for keys under 12 characters, where 4 would
/// give away too much.
String keyHint(String key) => key.length >= 12 ? key.substring(key.length - 4) : '';

bool isHttpUrlOrEmpty(String v) => v.isEmpty || v.startsWith('http://') || v.startsWith('https://');

/// The server a key is for: a key is never sent to another one than it was entered for.
String originOf(String url) {
  final u = Uri.tryParse(url);
  return u == null ? url : '${u.scheme}://${u.host}:${u.port}';
}
