/// Calling an LLM: one [LlmClient.generate] for every kind, so the
/// conversation host does not care which one is set.
///
///   * [OpenAiCompatible]: `POST {url}/chat/completions` (OpenAI, Gemini's
///     OpenAI-compatible endpoint, Ollama, LM Studio …)
///   * [ClaudeMessages]: `POST {url}/v1/messages` (Anthropic's Messages API)
///
/// The history is kept in smabo's own shape ([LlmMessage]) and turned into
/// each API's shape when sent. Tools are sent without `_meta`. An LLM inside
/// the phone can be added later as another [LlmClient].
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'tools.dart';

class ToolCall {
  ToolCall(this.id, this.name, this.args);
  final String id;
  final String name;
  final Map<String, dynamic> args;
}

/// One message of the conversation.
class LlmMessage {
  LlmMessage.user(this.text)
      : role = 'user',
        toolCalls = const [],
        toolCallId = null,
        toolName = null,
        image = null,
        isError = false;
  LlmMessage.assistant(this.text, [this.toolCalls = const []])
      : role = 'assistant',
        toolCallId = null,
        toolName = null,
        image = null,
        isError = false;
  LlmMessage.tool(String this.toolCallId, String this.toolName, this.text, {this.isError = false, this.image})
      : role = 'tool',
        toolCalls = const [];

  /// user, assistant or tool (a tool's result).
  final String role;
  final String text;
  final List<ToolCall> toolCalls;
  final String? toolCallId;
  final String? toolName;
  final bool isError;

  /// The picture a tool gave back.
  final ToolImage? image;

  /// The same tool result without its picture, saying [why] it is gone.
  LlmMessage withoutImage(String why) => LlmMessage.tool(toolCallId!, toolName!, '$text ($why)', isError: isError);
}

/// Take the pictures out of [history] ([why]: what the LLM reads instead).
/// True when there was one.
bool dropImages(List<LlmMessage> history, String why) {
  var any = false;
  for (var i = 0; i < history.length; i++) {
    if (history[i].image == null) continue;
    history[i] = history[i].withoutImage(why);
    any = true;
  }
  return any;
}

class LlmReply {
  LlmReply(this.text, this.toolCalls);
  final String text;
  final List<ToolCall> toolCalls;
}

class LlmError implements Exception {
  LlmError(this.message, {this.status});
  final String message;

  /// The HTTP status, when the server answered with an error.
  final int? status;
  @override
  String toString() => 'LlmError: $message';
}

abstract class LlmClient {
  Future<LlmReply> generate(String system, List<LlmMessage> history, List<ToolDef> tools);
  void close();
}

/// `<think>…</think>` some local models put before their answer.
final _think = RegExp(r'<think>[\s\S]*?</think>');
String cleanText(String s) => s.replaceAll(_think, '').trim();

Map<String, dynamic> _args(Object? a) {
  if (a is Map) return a.cast<String, dynamic>();
  if (a is String && a.trim().isNotEmpty) {
    try {
      final j = jsonDecode(a);
      if (j is Map) return j.cast<String, dynamic>();
    } on FormatException {
      throw LlmError('tool arguments are not JSON');
    }
  }
  return {};
}

abstract class _HttpLlm implements LlmClient {
  _HttpLlm(this.url, this.model, this.apiKey, this.timeout);
  final String url;
  final String model;
  final String apiKey;
  final Duration timeout;
  final HttpClient _http = HttpClient();

  @override
  void close() => _http.close(force: true);

  String get _base => url.endsWith('/') ? url.substring(0, url.length - 1) : url;

  Future<Map<String, dynamic>> post(String path, Map<String, String> headers, Map<String, dynamic> body) async {
    final Uri uri;
    try {
      uri = Uri.parse('$_base$path');
    } on FormatException {
      throw LlmError('the address is not a URL');
    }
    try {
      final req = await _http.postUrl(uri).timeout(timeout);
      req.headers.contentType = ContentType.json;
      headers.forEach(req.headers.set);
      req.add(utf8.encode(jsonEncode(body)));
      final res = await req.close().timeout(timeout);
      final text = await utf8.decodeStream(res).timeout(timeout);
      if (res.statusCode != 200) {
        throw LlmError('HTTP ${res.statusCode}: ${text.length > 300 ? '${text.substring(0, 300)}…' : text}',
            status: res.statusCode);
      }
      final j = jsonDecode(text);
      if (j is! Map) throw LlmError('the answer is not a JSON object');
      return j.cast<String, dynamic>();
    } on TimeoutException {
      throw LlmError('no answer in ${timeout.inSeconds} s');
    } on SocketException catch (e) {
      throw LlmError('cannot connect: ${e.message}');
    } on HttpException catch (e) {
      throw LlmError(e.message);
    } on FormatException {
      throw LlmError('the answer is not JSON');
    }
  }
}

class OpenAiCompatible extends _HttpLlm {
  OpenAiCompatible({required String url, required String model, String apiKey = '', Duration timeout = const Duration(seconds: 60)})
      : super(url, model, apiKey, timeout);

  /// A tool result is text only here, so a tool's picture follows its results
  /// as a user message.
  static List<Map<String, dynamic>> messages(String system, List<LlmMessage> history) => [
        if (system.isNotEmpty) {'role': 'system', 'content': system},
        for (final (i, m) in history.indexed) ...[
          switch (m.role) {
            'assistant' => {
                'role': 'assistant',
                'content': m.text.isEmpty && m.toolCalls.isNotEmpty ? null : m.text,
                if (m.toolCalls.isNotEmpty)
                  'tool_calls': [
                    for (final c in m.toolCalls)
                      {
                        'id': c.id,
                        'type': 'function',
                        'function': {'name': c.name, 'arguments': jsonEncode(c.args)},
                      }
                  ],
              },
            'tool' => {'role': 'tool', 'tool_call_id': m.toolCallId, 'content': m.text},
            _ => {'role': 'user', 'content': m.text},
          },
          // after the last result of one round: results must directly follow the calls
          if (m.role == 'tool' && (i + 1 == history.length || history[i + 1].role != 'tool'))
            ..._pictures(history, i),
        ]
      ];

  static List<Map<String, dynamic>> _pictures(List<LlmMessage> history, int last) {
    final parts = <Map<String, dynamic>>[];
    for (var i = last; i >= 0 && history[i].role == 'tool'; i--) {
      final p = history[i].image;
      if (p == null) continue;
      parts.insertAll(0, [
        {'type': 'text', 'text': '(The picture from the tool ${history[i].toolName})'},
        {
          'type': 'image_url',
          'image_url': {'url': 'data:${p.mime};base64,${p.data}'}
        },
      ]);
    }
    return [
      if (parts.isNotEmpty) {'role': 'user', 'content': parts}
    ];
  }

  static List<Map<String, dynamic>> toolList(List<ToolDef> tools) => [
        for (final t in tools)
          {
            'type': 'function',
            'function': {'name': t.name, 'description': t.description, 'parameters': t.inputSchema},
          }
      ];

  static LlmReply parse(Map<String, dynamic> j) {
    final choices = j['choices'];
    if (choices is! List || choices.isEmpty || choices.first is! Map) throw LlmError('no choices in the answer');
    final m = (choices.first as Map)['message'];
    if (m is! Map) throw LlmError('no message in the answer');
    final content = m['content'];
    final calls = <ToolCall>[];
    final raw = m['tool_calls'];
    if (raw is List) {
      var n = 0;
      for (final c in raw) {
        if (c is! Map || c['function'] is! Map) continue;
        final f = c['function'] as Map;
        final name = f['name'];
        if (name is! String) continue;
        n++;
        calls.add(ToolCall(c['id'] is String && (c['id'] as String).isNotEmpty ? c['id'] as String : 'call_$n', name,
            _args(f['arguments'])));
      }
    }
    return LlmReply(content is String ? cleanText(content) : '', calls);
  }

  @override
  Future<LlmReply> generate(String system, List<LlmMessage> history, List<ToolDef> tools) async {
    final j = await post('/chat/completions', {
      if (apiKey.isNotEmpty) 'authorization': 'Bearer $apiKey',
    }, {
      'model': model,
      'messages': messages(system, history),
      if (tools.isNotEmpty) 'tools': toolList(tools),
    });
    return parse(j);
  }
}

class ClaudeMessages extends _HttpLlm {
  ClaudeMessages(
      {String url = 'https://api.anthropic.com',
      required String model,
      required String apiKey,
      Duration timeout = const Duration(seconds: 60)})
      : super(url, model, apiKey, timeout);

  static const apiVersion = '2023-06-01';
  static const maxTokens = 1024;

  /// Claude takes tool results as user messages and wants the roles to
  /// alternate, so neighbouring messages of one role are joined.
  static List<Map<String, dynamic>> messages(List<LlmMessage> history) {
    final out = <Map<String, dynamic>>[];
    void add(String role, List<Map<String, dynamic>> blocks) {
      if (blocks.isEmpty) return;
      if (out.isNotEmpty && out.last['role'] == role) {
        (out.last['content'] as List).addAll(blocks);
      } else {
        out.add({'role': role, 'content': blocks});
      }
    }

    for (final m in history) {
      switch (m.role) {
        case 'assistant':
          add('assistant', [
            if (m.text.isNotEmpty) {'type': 'text', 'text': m.text},
            for (final c in m.toolCalls) {'type': 'tool_use', 'id': c.id, 'name': c.name, 'input': c.args},
          ]);
        case 'tool':
          add('user', [
            {
              'type': 'tool_result',
              'tool_use_id': m.toolCallId,
              'content': m.image == null
                  ? m.text
                  : [
                      {'type': 'text', 'text': m.text},
                      {
                        'type': 'image',
                        'source': {'type': 'base64', 'media_type': m.image!.mime, 'data': m.image!.data}
                      },
                    ],
              if (m.isError) 'is_error': true,
            }
          ]);
        default:
          add('user', [
            {'type': 'text', 'text': m.text}
          ]);
      }
    }
    return out;
  }

  static List<Map<String, dynamic>> toolList(List<ToolDef> tools) => [
        for (final t in tools) {'name': t.name, 'description': t.description, 'input_schema': t.inputSchema}
      ];

  static LlmReply parse(Map<String, dynamic> j) {
    final content = j['content'];
    if (content is! List) throw LlmError('no content in the answer');
    final text = StringBuffer();
    final calls = <ToolCall>[];
    for (final b in content) {
      if (b is! Map) continue;
      if (b['type'] == 'text' && b['text'] is String) text.write(b['text']);
      if (b['type'] == 'tool_use' && b['id'] is String && b['name'] is String) {
        calls.add(ToolCall(b['id'] as String, b['name'] as String, _args(b['input'])));
      }
    }
    return LlmReply(cleanText(text.toString()), calls);
  }

  @override
  Future<LlmReply> generate(String system, List<LlmMessage> history, List<ToolDef> tools) async {
    final j = await post('/v1/messages', {
      'x-api-key': apiKey,
      'anthropic-version': apiVersion,
    }, {
      'model': model,
      'max_tokens': maxTokens,
      if (system.isNotEmpty) 'system': system,
      'messages': messages(history),
      if (tools.isNotEmpty) 'tools': toolList(tools),
    });
    return parse(j);
  }
}
