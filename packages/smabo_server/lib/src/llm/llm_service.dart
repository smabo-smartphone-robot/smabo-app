/// The server's LLM side in one place: the tool layer, the conversation host,
/// the MCP server and the settings APIs.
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
///   GET, POST /tools/config   what the tools may do, for the LLM and the MCP server
///                      alike (permissions.dart)
///   POST /mcp          the MCP server (mcp.dart)
library;

import 'dart:async';
import 'dart:io';

import '../speech_input.dart';
import 'agent.dart';
import 'http_json.dart';
import 'inbox.dart';
import 'llm_client.dart';
import 'llm_config.dart';
import 'mcp.dart';
import 'tools.dart';

class LlmService {
  LlmService(ToolHost host, {required String version, required this.log, SpeechInput? speech, DateTime Function()? now})
      : speech = speech ?? SpeechInput(log: log),
        config = LlmConfig() {
    this.speech.save = save;
    tools = ToolExecutor(host);
    agent = Agent(tools: tools, config: () => config, log: log, onReply: (r) => onReply?.call(r));
    inbox = LlmInbox(agent, log: log, resend: (r) => onReply?.call(r), now: now);
    mcp = McpServer(tools, version: version);
  }

  /// Speech recognition: not the LLM's, only kept in the same place ([useStore]).
  final SpeechInput speech;

  /// `/llm/prompt` from extensions.
  late final LlmInbox inbox;
  late final ToolExecutor tools;
  final LlmConfig config;
  final void Function(String) log;
  late final Agent agent;
  late final McpServer mcp;
  LlmConfigStore? _store;

  /// Each exchange's outcome (the server sends it as `/llm/response`).
  void Function(AgentReply)? onReply;

  final _changes = StreamController<void>.broadcast();

  /// The settings changed (smabo-app shows whether it is on).
  Stream<void> get changes => _changes.stream;

  /// Read the saved settings from [store] and save changes there.
  Future<void> useStore(LlmConfigStore store) async {
    _store = store;
    try {
      final j = await store.load();
      if (j != null) {
        config.applyUnchecked(j);
        speech.config.applySaved(j);
        tools.permissions.applySaved(j);
      }
    } catch (e) {
      log('llm: could not read the settings: $e');
    }
  }

  /// Write every setting to the store (the speech recognition's and the tools' too).
  Future<void> save() async {
    try {
      await _store?.save({...config.toJson(withKey: true), ...speech.config.toSaved(), ...tools.permissions.toJson()});
    } catch (e) {
      log('llm: could not save the settings: $e');
    }
  }

  /// Change some settings and save them; an error message and no change when
  /// they cannot be used ([LlmConfig.patch]).
  Future<String?> change(Map<String, dynamic> patch) async {
    final wasOn = config.enabled;
    final err = config.patch(patch);
    if (err != null) return err;
    // nothing it started goes on moving; what the MCP server's apps started does
    if (wasOn && !config.enabled && tools.movingFor == 'agent') tools.stopMoves(ToolReason.turnedOff);
    agent.reset();
    await save();
    log('llm: settings changed (${[for (final k in patch.keys) k == 'api_key' ? '$k (hidden)' : k].join(', ')})');
    if (!_changes.isClosed) _changes.add(null);
    return null;
  }

  /// Change what the tools may do ([ToolPermissions.patch]) and save it.
  Future<String?> changePermissions(Map<String, dynamic> patch) async {
    final err = tools.permissions.patch(patch);
    if (err != null) return err;
    if (tools.moving != null && !tools.permissions.allowMotion) tools.stopMoves(ToolReason.turnedOff);
    agent.reset(); // it may have said it cannot
    await save();
    log('tools: allowed: ${[for (final e in tools.permissions.toJson().entries) if (e.value == true) e.key].join(', ')}');
    return null;
  }

  void close() {
    tools.stopMoves(ToolReason.turnedOff);
    tools.close();
    _changes.close();
  }

  /// Handle [req] when it is for `/mcp`, `/tools/config` or `/llm/...`; false otherwise.
  Future<bool> handle(HttpRequest req) async {
    if (req.method == 'OPTIONS') return false; // the gateway answers preflights
    if (await mcp.handle(req)) return true;
    if (await tools.permissions.handle(req, changePermissions)) return true;
    final seg = req.uri.pathSegments;
    if (seg.length != 2 || seg[0] != 'llm') return false;
    switch ((req.method, seg[1])) {
      case ('GET', 'config'):
        await sendJson(req, 200, config.toJson());
      case ('POST', 'config'):
        final body = await readJson(req);
        if (body == null) return sendJson(req, 400, {'error': 'bad_json', 'message': 'The body must be a JSON object'});
        final err = await change(body);
        if (err != null) return sendJson(req, 400, {'error': 'bad_value', 'message': err});
        await sendJson(req, 200, config.toJson());
      case ('POST', 'test'):
        await sendJson(req, 200, await test());
      case ('POST', 'chat'):
        final body = await readJson(req);
        final text = body?['text'];
        final speak = body?['speak'] ?? true;
        if (text is! String || text.trim().isEmpty || speak is! bool) {
          return sendJson(req, 400, {'error': 'bad_value', 'message': 'The body must be {"text": "...", "speak"?: true|false}'});
        }
        if (!config.enabled) return sendJson(req, 409, {'error': 'llm_off', 'message': 'The LLM is off'});
        final reply = await agent.hear(text, via: 'text', speak: speak);
        await sendJson(req, 200, reply?.toJson() ?? {'ok': false, 'error': 'nothing to answer'});
      default:
        await sendJson(req, 404, {'error': 'not_found', 'message': 'No such LLM API'});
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
}
