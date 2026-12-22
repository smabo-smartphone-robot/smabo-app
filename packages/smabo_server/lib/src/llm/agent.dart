/// The conversation host (Agent): what the phone heard (or text typed to it)
/// → the LLM → tools → the reply read aloud.
///
///   * input comes as speech (what was recognised, speech_input.dart) or as text
///     (`/llm/prompt`, `POST /llm/chat`); both share one conversation
///   * every exchange ends in one [AgentReply] ([onReply]: the server sends it as
///     `/llm/response`)
///   * runs only when [LlmConfig.enabled] is on; utterances that come while it
///     is busy wait their turn, [maxWaiting] at most, and no more than
///     [maxPerMinute] are taken in a minute: whatever keeps sending text, a paid
///     LLM is not called without end
///   * every request sends the tool list from the tool layer, without `say`:
///     the host reads the LLM's text aloud itself (text that comes with tool
///     calls is said first)
///   * at most [LlmConfig.maxSteps] rounds of tool calls per utterance
///   * keeps the last [LlmConfig.historyTurns] exchanges and forgets them after
///     [LlmConfig.historyResetMin] minutes of silence
///   * every tool goes through the tool layer, which checks it; the LLM's
///     answer is not trusted here
///   * while the tools may move the robot, a stop word ([isStopWord]) stops it at
///     once, without asking the LLM and without waiting in the queue; what was
///     being answered (or waiting) ends there
///   * turned off while it answers, it goes no further; a move another caller
///     started goes on, and a stop word still stops it
///   * a picture is sent only while the exchange it was taken in lasts
library;

import 'dart:async';

import 'llm_client.dart';
import 'llm_config.dart';
import 'tools.dart';

class Agent {
  Agent({
    required this.tools,
    required this.config,
    required this.log,
    LlmClient Function(LlmConfig)? makeClient,
    DateTime Function()? now,
    this.onReply,
  })  : _makeClient = makeClient ?? ((c) => c.client()),
        _now = now ?? DateTime.now;

  final ToolExecutor tools;
  final LlmConfig Function() config;
  final void Function(String) log;
  final LlmClient Function(LlmConfig) _makeClient;
  final DateTime Function() _now;

  /// Each exchange's outcome.
  final void Function(AgentReply)? onReply;

  final List<LlmMessage> history = [];
  DateTime? _lastHeard;
  Future<void> _queue = Future.value();

  static const maxWaiting = 3;
  static const maxPerMinute = 10;
  int _open = 0; // being answered or waiting
  final List<DateTime> _taken = [];

  /// Counts the stop words; an exchange heard before one does not go on.
  int _stopped = 0;

  static final _stopWords = RegExp(r'止まれ|止まって|止めて|とまれ|とまって|ストップ|停止|やめて|\bstop\b|\bhalt\b', caseSensitive: false);
  static bool isStopWord(String text) => _stopWords.hasMatch(text);

  /// Busy answering (for tests and the log).
  bool busy = false;

  /// Forget the conversation (e.g. when the settings change).
  void reset() {
    history.clear();
    _lastHeard = null;
  }

  /// Answer [text] ([via]: speech or text). [speak]: read the reply aloud.
  /// [id]: goes back in the reply; [asker]: who gets it (see [AgentReply]).
  /// Null when there is nothing to answer (empty, or speech while off).
  Future<AgentReply?> hear(String text, {String via = 'speech', bool speak = true, String? id, Object? asker}) {
    AgentReply turnedAway(String input, String why) =>
        AgentReply(input, via, const [], ok: false, error: why, id: id, asker: asker, taken: false);
    final input = text.trim();
    if (input.isEmpty) return Future.value(null);
    final stops = tools.permissions.allowMotion && isStopWord(input);
    if (!config().enabled) {
      // an app outside may be moving it (the MCP server works while the LLM is off)
      if (stops && tools.moving != null) tools.stopMoves(ToolReason.stopped);
      if (via == 'speech') return Future.value(null);
      final r = turnedAway(input, 'the LLM is off');
      onReply?.call(r);
      return Future.value(r);
    }
    if (stops) {
      final active = _open > 0 || tools.moving != null;
      tools.stopMoves(ToolReason.stopped);
      if (active) {
        _stopped++;
        log('agent: stopped by "$input"');
        final r = AgentReply(input, via, const [], id: id, asker: asker); // the exchange it ended says so
        onReply?.call(r);
        return Future.value(r);
      }
    }
    final now = _now();
    _taken.removeWhere((t) => now.difference(t) >= const Duration(minutes: 1));
    if (_open > maxWaiting || _taken.length >= maxPerMinute) {
      final why = _open > maxWaiting ? 'too many are waiting' : 'more than $maxPerMinute in a minute';
      log('agent: not answered ($why)');
      final r = turnedAway(input, why);
      onReply?.call(r);
      return Future.value(r);
    }
    _taken.add(now);
    _open++;
    final done = Completer<AgentReply?>();
    final stoppedBefore = _stopped;
    _queue = _queue.then((_) => _answer(input, via, speak, stoppedBefore)).then((a) {
      final r = a?.to(id, asker);
      if (r != null) onReply?.call(r);
      done.complete(r);
    }).catchError((Object e) {
      log('agent: $e');
      if (!done.isCompleted) done.complete(AgentReply(input, via, const [], ok: false, error: '$e', id: id, asker: asker));
    }).whenComplete(() => _open--);
    return done.future;
  }

  Future<AgentReply?> _answer(String text, String via, bool speak, int stoppedBefore) async {
    final cfg = config();
    if (_stopped != stoppedBefore) return AgentReply(text, via, const [], ok: false, error: ToolReason.stopped);
    if (!cfg.enabled) return via == 'speech' ? null : AgentReply(text, via, const [], ok: false, error: 'the LLM is off');
    final said = <String>[];
    Future<void> say(String t) async {
      said.add(t);
      if (speak) await _say(t);
    }

    final now = _now();
    if (_lastHeard != null && now.difference(_lastHeard!) > Duration(minutes: cfg.historyResetMin)) {
      history.clear();
    }
    _lastHeard = now;
    trimHistory(history, cfg.historyTurns);
    history.add(LlmMessage.user(text));
    log('agent: ${via == 'speech' ? 'heard' : 'read'} "$text"');
    final problem = cfg.problem;
    if (problem != null) {
      log('agent: the LLM is not set ($problem)');
      await say(cfg.failureLine);
      return AgentReply(text, via, said, ok: false, error: problem);
    }
    dropImages(history, 'the picture is no longer attached');
    busy = true;
    final client = _makeClient(cfg);
    // stopped by a word, or (when this exchange moved the robot) by anyone
    final stopsBefore = tools.stops;
    var moved = false;
    bool halted() => _stopped != stoppedBefore || (moved && tools.stops != stopsBefore);
    Future<AgentReply> halt() async {
      log('agent: ended, the robot was stopped');
      await say(cfg.stoppedLine);
      return AgentReply(text, via, said, ok: false, error: ToolReason.stopped);
    }

    AgentReply off() => AgentReply(text, via, said, ok: false, error: 'the LLM is off');

    try {
      if (cfg.thinkingExpression.isNotEmpty) {
        unawaited(tools.call(BuiltinTools.setExpression, {'name': cfg.thinkingExpression}, caller: 'agent'));
      }
      for (var step = 0; step < cfg.maxSteps; step++) {
        final offered = [for (final t in await tools.list()) if (t.name != BuiltinTools.say) t];
        if (halted()) return await halt();
        if (!cfg.enabled) return off();
        LlmReply reply;
        try {
          final prompt = cfg.promptFor(offered);
          try {
            reply = await client.generate(prompt, history, offered);
          } on LlmError catch (e) {
            // a server whose model cannot see refuses the picture: go on without it
            if (e.status == null || !dropImages(history, 'this LLM could not be given the picture')) rethrow;
            log('agent: ${e.message}; asking again without the picture');
            reply = await client.generate(prompt, history, offered);
          }
        } on LlmError catch (e) {
          log('agent: ${e.message}');
          await say(cfg.failureLine);
          return AgentReply(text, via, said, ok: false, error: e.message);
        }
        if (halted()) return await halt();
        if (!cfg.enabled) return off();
        history.add(LlmMessage.assistant(reply.text, reply.toolCalls));
        if (reply.text.isNotEmpty) await say(reply.text);
        if (reply.toolCalls.isEmpty) return AgentReply(text, via, said);
        for (final c in reply.toolCalls) {
          if (offered.any((t) => t.name == c.name && t.moves)) moved = true;
          final r = halted() || !cfg.enabled
              ? ToolResult.rejected(ToolReason.stopped) // the rest of a round that was stopped
              : c.name == BuiltinTools.say
                  ? ToolResult.rejected(ToolReason.unknownTool) // not offered: the host speaks the text itself
                  : await tools.call(c.name, c.args, caller: 'agent');
          if (r.image != null) dropImages(history, 'a newer picture was taken'); // one at a time
          history.add(LlmMessage.tool(c.id, c.name, r.text, isError: !r.ok, image: r.image));
        }
      }
      log('agent: stopped after ${cfg.maxSteps} rounds of tool calls');
      await say(cfg.tooManyStepsLine);
      return AgentReply(text, via, said, ok: false, error: 'too many tool calls');
    } finally {
      client.close();
      busy = false;
    }
  }

  Future<void> _say(String text) => tools.call(BuiltinTools.say, {'text': text}, caller: 'agent');
}

/// One exchange: what was heard or read, and what the robot answered.
class AgentReply {
  AgentReply(this.input, this.via, this.texts, {this.ok = true, this.error, this.id, this.asker, this.taken = true});

  /// The id it was asked with (`/llm/prompt`), or the one the server gave the utterance.
  final String? id;

  /// The program whose [id] it is; null: the server's own, the same for everyone.
  final Object? asker;

  /// False: turned away (the LLM off, too many at once), so it may be asked again.
  final bool taken;

  AgentReply to(String? id, Object? asker) =>
      AgentReply(input, via, texts, ok: ok, error: error, id: id, asker: asker, taken: taken);

  final String input;

  /// speech or text.
  final String via;

  /// What it said (or would have said), in order.
  final List<String> texts;
  final bool ok;
  final String? error;

  String get text => texts.join(' ');

  Map<String, dynamic> toJson({bool withId = true}) => {
        if (withId && id != null) 'id': id,
        'prompt': input,
        'via': via,
        'text': text,
        'ok': ok,
        if (error != null) 'error': error,
      };
}

/// Keep the last [turns] exchanges (an exchange starts at a user message, so a
/// tool call is never cut from its result).
void trimHistory(List<LlmMessage> history, int turns) {
  final starts = [
    for (var i = 0; i < history.length; i++)
      if (history[i].role == 'user') i
  ];
  if (starts.length <= turns) return;
  final cut = turns == 0 ? history.length : starts[starts.length - turns];
  history.removeRange(0, cut);
}
