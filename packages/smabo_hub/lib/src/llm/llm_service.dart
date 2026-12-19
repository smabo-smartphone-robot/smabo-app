/// The hub's LLM side in one place: the tool layer, the conversation host,
/// the MCP server and the settings API.
///
///   GET  /llm/config   the settings (the API key only as `api_key_set` and its last 4
///                      characters, `api_key_hint`)
///   POST /llm/config   change some of them → the settings
///   POST /llm/test     a short exchange with the LLM as set, calling
///                      get_status once → {ok, text, tool_call_ok, error}
///   POST /llm/chat     {text, speak?}: talk to the conversation host in text
///                      (speak, default true: the robot also reads the reply
///                      aloud) → {input, via, text, ok, error?} when it has
///                      answered; 409 while the LLM is off
///   POST /mcp          the MCP server (mcp.dart)
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'agent.dart';
import 'llm_client.dart';
import 'llm_config.dart';
import 'mcp.dart';
import 'stt.dart';
import 'tools.dart';

const _cors = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Methods': 'GET, POST, PATCH, DELETE, OPTIONS',
  'Access-Control-Allow-Headers': 'Content-Type',
};

class LlmService {
  LlmService(ToolHost host, {required String version, required this.log, DateTime Function()? now})
      : _now = now ?? DateTime.now,
        config = LlmConfig() {
    tools = ToolExecutor(host,
        allowMotion: () => config.allowMotion,
        allowCamera: () => config.allowCamera,
        allowLocation: () => config.allowLocation);
    agent = Agent(tools: tools, config: () => config, log: log, onReply: (r) => onReply?.call(r));
    mcp = McpServer(tools, version: version);
  }

  final DateTime Function() _now;
  late final ToolExecutor tools;
  final LlmConfig config;
  final void Function(String) log;
  late final Agent agent;
  late final McpServer mcp;
  LlmConfigStore? _store;

  /// Each exchange's outcome (the hub sends it as `/llm/reply`).
  void Function(AgentReply)? onReply;

  final _changes = StreamController<void>.broadcast();

  /// The settings changed (smabo-app follows [LlmConfig.stt] with the mic).
  Stream<void> get changes => _changes.stream;

  /// Whether speech recognised by [source] (phone or api) is answered: only
  /// the one source chosen in [LlmConfig.stt]. An extension's text is taken by
  /// the id of the recording it answers ([askExtension], [takeAnswer]).
  bool answersSpeechFrom(String source) => config.stt == source;

  /// How long an extension may take to turn a recording into text.
  static const audioAnswerWithin = Duration(seconds: 60);

  /// Recordings sent to the extension(s) and not answered yet: id → when.
  final Map<String, DateTime> _asked = {};
  // ids of an earlier run are not taken for this one's
  final String _run = Random().nextInt(1 << 32).toRadixString(16);
  int _lastAsked = 0;

  /// The id for a recording going to the extension(s) when the LLM waits for
  /// its text; null when it is only sent out.
  String? askExtension() {
    if (!config.enabled || config.stt != 'extension') return null;
    final id = 'stt-$_run-${++_lastAsked}';
    _asked[id] = _now();
    return id;
  }

  /// Whether [id] is a recording still waiting for its text. Each is answered
  /// once: what comes late, again, or without having been asked for does not
  /// reach the LLM.
  bool takeAnswer(String id) {
    final now = _now();
    _asked.removeWhere((_, t) => now.difference(t) > audioAnswerWithin);
    if (_asked.remove(id) != null) return true;
    log('stt: ignored text from an extension (no recording is waiting for "$id")');
    return false;
  }

  /// An extension could not recognise the recording: say so, like the
  /// transcription API's failure.
  Future<void> recognitionFailed(String error) async {
    log('stt: the extension could not recognise it: $error');
    await tools.call(BuiltinTools.say, {'text': config.failureLine}, caller: 'agent');
  }

  /// Whether the hub should send recordings to the transcription API.
  bool get transcribes => config.enabled && config.stt == 'api';

  /// The text heard in a recording ([base64Wav], as in `/speech/audio`), from
  /// the transcription API; null when nothing was heard or it failed (then the
  /// robot says it cannot reach its brain).
  Future<String?> transcribe(String base64Wav, {Transcriber Function(LlmConfig)? make}) async {
    final problem = config.sttProblem;
    if (problem != null) {
      log('stt: not set ($problem)');
      await tools.call(BuiltinTools.say, {'text': config.failureLine}, caller: 'agent');
      return null;
    }
    final List<int> wav;
    try {
      wav = base64Decode(base64Wav);
    } on FormatException {
      log('stt: the recording is not base64');
      return null;
    }
    try {
      final text = await (make ?? (c) => c.transcriber())(config).transcribe(wav);
      log(text.isEmpty ? 'stt: heard nothing' : 'stt: heard "$text"');
      return text.isEmpty ? null : text;
    } on LlmError catch (e) {
      log('stt: ${e.message}');
      await tools.call(BuiltinTools.say, {'text': config.failureLine}, caller: 'agent');
      return null;
    }
  }

  /// Read the saved settings from [store] and save changes there.
  Future<void> useStore(LlmConfigStore store) async {
    _store = store;
    try {
      final j = await store.load();
      if (j != null) config.applyUnchecked(j);
    } catch (e) {
      log('llm: could not read the settings: $e');
    }
  }

  /// Change some settings and save them; an error message and no change when
  /// they cannot be used ([LlmConfig.patch]).
  Future<String?> change(Map<String, dynamic> patch) async {
    final wasOn = config.enabled;
    final err = config.patch(patch);
    if (err != null) return err;
    // nothing it started goes on moving
    if (tools.moving != null && (!config.allowMotion || (wasOn && !config.enabled))) {
      tools.stopMoves(ToolReason.turnedOff);
    }
    agent.reset();
    if (!config.enabled || config.stt != 'extension') _asked.clear();
    try {
      await _store?.save(config.toJson(withKey: true));
    } catch (e) {
      log('llm: could not save the settings: $e');
    }
    const secret = {'api_key', 'stt_api_key'};
    log('llm: settings changed (${[for (final k in patch.keys) secret.contains(k) ? '$k (hidden)' : k].join(', ')})');
    if (!_changes.isClosed) _changes.add(null);
    return null;
  }

  void close() {
    tools.stopMoves(ToolReason.turnedOff);
    tools.close();
    _changes.close();
  }

  /// Handle [req] when it is for `/mcp` or `/llm/...`; false otherwise.
  Future<bool> handle(HttpRequest req) async {
    if (req.method == 'OPTIONS') return false; // the gateway answers preflights
    if (await mcp.handle(req)) return true;
    final seg = req.uri.pathSegments;
    if (seg.length != 2 || seg[0] != 'llm') return false;
    _cors.forEach(req.response.headers.set);
    switch ((req.method, seg[1])) {
      case ('GET', 'config'):
        await _json(req, 200, config.toJson());
      case ('POST', 'config'):
        final body = await _body(req);
        if (body == null) return _json(req, 400, {'error': 'bad_json', 'message': 'The body must be a JSON object'});
        final err = await change(body);
        if (err != null) return _json(req, 400, {'error': 'bad_value', 'message': err});
        await _json(req, 200, config.toJson());
      case ('POST', 'test'):
        await _json(req, 200, await test());
      case ('POST', 'chat'):
        final body = await _body(req);
        final text = body?['text'];
        final speak = body?['speak'] ?? true;
        if (text is! String || text.trim().isEmpty || speak is! bool) {
          return _json(req, 400, {'error': 'bad_value', 'message': 'The body must be {"text": "...", "speak"?: true|false}'});
        }
        if (!config.enabled) return _json(req, 409, {'error': 'llm_off', 'message': 'The LLM is off'});
        final reply = await agent.hear(text, via: 'text', speak: speak);
        await _json(req, 200, reply?.toJson() ?? {'ok': false, 'error': 'nothing to answer'});
      default:
        await _json(req, 404, {'error': 'not_found', 'message': 'No such LLM API'});
    }
    return true;
  }

  /// Try the LLM as set: one question that needs get_status, then its answer.
  Future<Map<String, dynamic>> test() async {
    final problem = config.problem;
    if (problem != null) return {'ok': false, 'error': problem};
    final client = config.client();
    final status = (await tools.list()).where((t) => t.name == BuiltinTools.getStatus).toList();
    final question = config.language == 'en'
        ? 'This is a test. Use get_status and tell me in one sentence which parts are connected.'
        : 'テストです。get_status を使って、つながっている部品を 1 文で教えてください。';
    final history = [LlmMessage.user(question)];
    var toolCallOk = false;
    try {
      for (var step = 0; step < 3; step++) {
        final reply = await client.generate(config.prompt, history, status);
        history.add(LlmMessage.assistant(reply.text, reply.toolCalls));
        if (reply.toolCalls.isEmpty) {
          return {'ok': true, 'text': reply.text, 'tool_call_ok': toolCallOk};
        }
        for (final c in reply.toolCalls) {
          final r = c.name == BuiltinTools.getStatus
              ? await tools.call(c.name, c.args, caller: 'test')
              : ToolResult.rejected(ToolReason.unknownTool);
          if (r.ok) toolCallOk = true;
          history.add(LlmMessage.tool(c.id, c.name, r.text, isError: !r.ok));
        }
      }
      return {'ok': true, 'text': '', 'tool_call_ok': toolCallOk};
    } on LlmError catch (e) {
      return {'ok': false, 'tool_call_ok': toolCallOk, 'error': e.message};
    } finally {
      client.close();
    }
  }

  static Future<Map<String, dynamic>?> _body(HttpRequest req) async {
    try {
      final j = jsonDecode(await utf8.decodeStream(req));
      return j is Map ? j.cast<String, dynamic>() : null;
    } on FormatException {
      return null;
    }
  }

  static Future<bool> _json(HttpRequest req, int status, Object body) async {
    req.response.statusCode = status;
    req.response.headers.contentType = ContentType.json;
    req.response.add(utf8.encode(jsonEncode(body)));
    await req.response.close();
    return true;
  }
}
