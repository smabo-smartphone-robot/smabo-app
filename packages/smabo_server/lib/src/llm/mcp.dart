/// The MCP server: a thin door in front of the tool layer, for LLM hosts
/// outside (Claude Code, Gemini CLI, LM Studio …). Every call goes through the
/// same [ToolExecutor] as the server's own conversation host.
///
/// Streamable HTTP, in its smallest form, at `/mcp` on the server's port:
///   * POST one JSON-RPC message; requests are answered with `application/json`,
///     notifications with 202
///   * GET (a stream from the server) is not offered: 405. So the tool list
///     has no change notifications (`listChanged: false`); hosts read it again
///   * methods: initialize, ping, tools/list, tools/call
///   * a request from a web page of another site is refused (origin.dart)
library;

import 'dart:convert';
import 'dart:io';

import 'senses.dart';
import 'tools.dart';

const mcpPath = '/mcp';
const mcpProtocolVersions = ['2025-06-18', '2025-03-26', '2024-11-05'];

class McpServer {
  McpServer(this.tools, {required this.version});
  final ToolExecutor tools;
  final String version;

  static const _readsOnly = {BuiltinTools.getStatus, BuiltinTools.look, ...SenseTools.all};

  /// Handle [req] when it is for `/mcp`; false otherwise.
  Future<bool> handle(HttpRequest req) async {
    if (req.uri.path != mcpPath) return false;
    final res = req.response;
    if (req.method != 'POST') {
      res.statusCode = HttpStatus.methodNotAllowed;
      res.headers.set('allow', 'POST');
      await res.close();
      return true;
    }
    Object? msg;
    try {
      msg = jsonDecode(await utf8.decodeStream(req));
    } on FormatException {
      msg = null;
    }
    final answer = msg is Map ? await rpc(msg.cast<String, dynamic>()) : _error(null, -32700, 'Parse error');
    if (answer == null) {
      res.statusCode = HttpStatus.accepted;
    } else {
      res.headers.contentType = ContentType.json;
      res.add(utf8.encode(jsonEncode(answer)));
    }
    await res.close();
    return true;
  }

  /// One JSON-RPC message → its answer (null for a notification).
  Future<Map<String, dynamic>?> rpc(Map<String, dynamic> m) async {
    final id = m['id'];
    final method = m['method'];
    if (method is! String) return _error(id, -32600, 'Invalid Request');
    if (id == null) return null; // a notification (e.g. notifications/initialized)
    final params = m['params'] is Map ? (m['params'] as Map).cast<String, dynamic>() : <String, dynamic>{};
    switch (method) {
      case 'initialize':
        final asked = params['protocolVersion'];
        return _result(id, {
          'protocolVersion': mcpProtocolVersions.contains(asked) ? asked : mcpProtocolVersions.first,
          'capabilities': {
            'tools': {'listChanged': false}
          },
          'serverInfo': {'name': 'smabo-server', 'version': version},
          'instructions': 'Tools of smabo, a small robot whose face is a smartphone.',
        });
      case 'ping':
        return _result(id, {});
      case 'tools/list':
        return _result(id, {
          'tools': [
            for (final t in await tools.list())
              {
                'name': t.name,
                'description': t.description,
                'inputSchema': t.inputSchema,
                'annotations': {
                  'readOnlyHint': _readsOnly.contains(t.name),
                  if (t.moves) 'destructiveHint': true, // it moves a real robot
                },
              }
          ]
        });
      case 'tools/call':
        final name = params['name'];
        final args = params['arguments'];
        if (name is! String) return _error(id, -32602, 'name is missing');
        if (args != null && args is! Map) return _error(id, -32602, 'arguments must be an object');
        // one that may not be used now is refused with the reason, not as unknown
        if (!tools.all().any((t) => t.name == name)) return _error(id, -32602, 'Unknown tool: $name');
        final r = await tools.call(name, args == null ? {} : (args as Map).cast<String, dynamic>(), caller: 'mcp');
        return _result(id, {
          'content': [
            {'type': 'text', 'text': r.text},
            if (r.image != null) {'type': 'image', 'data': r.image!.data, 'mimeType': r.image!.mime},
          ],
          'isError': !r.ok,
        });
      default:
        return _error(id, -32601, 'Method not found: $method');
    }
  }

  static Map<String, dynamic> _result(Object? id, Map<String, dynamic> result) =>
      {'jsonrpc': '2.0', 'id': id, 'result': result};

  static Map<String, dynamic> _error(Object? id, int code, String message) => {
        'jsonrpc': '2.0',
        'id': id,
        'error': {'code': code, 'message': message}
      };
}
