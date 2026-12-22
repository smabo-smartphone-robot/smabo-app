/// What is said to the robot, and what it answers: between the topics and the
/// speech recognition (speech_input.dart) and the LLM (llm/).
///
///   - `/speech/audio` (a recording) becomes text where the settings say: at a
///     transcription API, or by a program that asked for the recordings and
///     answers on `/speech_to_text` with the same id
///   - `/speech_to_text` of whoever hears (it sends `/speech/audio`, or said it
///     will: the phone) is what its own recognition heard. Anyone else's only
///     tells, unless it answers a recording
///   - `/llm/prompt` is text for the LLM; every answer goes out as `/llm/response`
///   - `/tools/list` and `/tools/result`: tools other programs add for the LLM
///   - what the phone senses, for the LLM's tools
library;

import 'dart:async';
import 'dart:convert';

import 'conn.dart';
import 'frames.dart' as frames;
import 'llm/agent.dart';
import 'llm/inbox.dart';
import 'llm/llm_service.dart';
import 'llm/tools.dart';
import 'router.dart';
import 'speech_input.dart';

class Conversation {
  Conversation(this._router, this._llm, this._speech, {required this.tellPeople}) {
    _router
      ..on('/speech/audio', _onRecording)
      ..on('/speech_to_text', _onText)
      ..on('/llm/prompt', _onPrompt)
      ..on('/tools/list', (c, msg, frame) => _keep(() => _llm.tools.register(c, frame, c.send)))
      ..on('/tools/result', (c, msg, frame) => _keep(() => _llm.tools.onToolResult(c, frame)))
      ..onLeave(_left);
    for (final topic in const ['/speech/say/result', '/robot_face/expression/result', '/camera/snapshot/result']) {
      _router.on(topic, (c, msg, frame) {
        _llm.tools.onCommandResult(frame);
        return true;
      });
    }
    final senses = _llm.tools.senses;
    _sense('/vision/config', (_, frame) => senses.onVisionConfig(frames.dataJson(frame)));
    _sense('/vision/detections', (msg, _) => senses.onDetections(msg));
    _sense('/imu/data', (msg, _) => senses.onImu(msg));
    _sense('/gps/fix', (msg, _) => senses.onGps(msg));
    _llm
      ..onReply = _reply
      ..inbox.resend = _replyAgain;
    _speech.onFailed = _failed;
  }

  final Router _router;
  final LlmService _llm;
  final SpeechInput _speech;

  /// A notice to those who operate the robot.
  final void Function(String) tellPeople;

  /// [use] it, and do not hand it on.
  static bool _keep(void Function() use) {
    use();
    return false;
  }

  // ── what the phone senses ───────────────────────────────────────────────
  /// Whose data of a topic is used: the first that sends it, until it leaves.
  final Map<String, Conn> _source = {};

  void _sense(String topic, void Function(Map<String, dynamic> msg, Map<String, dynamic> frame) use) =>
      _router.on(topic, (c, msg, frame) {
        if (identical(_source.putIfAbsent(topic, () => c), c)) use(msg, frame);
        return true;
      });

  void _left(Conn c) {
    _llm.tools.removeOwner(c);
    _source.removeWhere((topic, from) {
      if (!identical(from, c)) return false;
      _llm.tools.senses.onGone(topic);
      return true;
    });
  }

  // ── speech ──────────────────────────────────────────────────────────────
  bool _onRecording(Conn c, Map<String, dynamic> msg, Map<String, dynamic> frame) {
    _speech.locale = frames.textOf(msg, 'language') ?? _speech.locale;
    if (_speech.config.source == 'api') unawaited(_transcribe(msg));
    // withheld: e.g. kept for the server's own speech-to-text
    if (_router.withheld.contains('/speech/audio') || !_router.asked('/speech/audio', besides: c)) return true;
    final id = _speech.askExtension();
    if (id == null) return true;
    _router.send('/speech/audio', jsonEncode({...frame, 'msg': {...msg, 'id': id}}), from: c);
    return false;
  }

  bool _onText(Conn c, Map<String, dynamic> msg, Map<String, dynamic> frame) {
    final id = frames.textOf(msg, 'id');
    final text = (frames.textOf(msg, 'text') ?? '').trim();
    final asked = id != null && _speech.takeAnswer(id);
    final error = frames.textOf(msg, 'error');
    if (asked && error != null) {
      _speech.failed('the extension could not recognise it: $error');
      return false;
    }
    if (text.isEmpty) return false;
    final heardByItself = id == null && _speech.config.source == 'phone' && c.sends('/speech/audio');
    if (asked || heardByItself) _heard(text, id: id);
    return true;
  }

  /// What was said has become text: the conversation host answers it while
  /// the LLM is on.
  void _heard(String text, {String? id}) => unawaited(_llm.agent.hear(text, id: id ?? _speech.newId()));

  /// A recording, to the transcription API.
  Future<void> _transcribe(Map<String, dynamic> msg) async {
    final wav = frames.textOf(msg, 'data');
    if (wav == null) return;
    final text = await _speech.transcribe(wav);
    if (text == null) return;
    _router.send('/speech_to_text', frames.pub('/speech_to_text', {'text': text}));
    _heard(text);
  }

  /// Speech could not be recognised: the robot says so when it would have
  /// answered, and the people are told why.
  void _failed(String error) {
    tellPeople(jsonEncode({'op': 'notice', 'source': 'speech', 'event': 'failed', 'message': error}));
    if (_llm.config.enabled) {
      unawaited(_llm.tools.call(BuiltinTools.say, {'text': _llm.config.failureLine}, caller: 'agent'));
    }
  }

  // ── the LLM ─────────────────────────────────────────────────────────────
  bool _onPrompt(Conn c, Map<String, dynamic> msg, Map<String, dynamic> _) {
    final input = LlmInput.parse(msg);
    if (input != null) unawaited(_llm.inbox.take(c.program, input));
    return false;
  }

  /// The conversation host answered. The id a program asked with goes back to
  /// that one only: another may be using the same.
  void _reply(AgentReply r) {
    for (final c in _router.clients.toList()) {
      _router.sendTo(c, '/llm/response',
          frames.pub('/llm/response', r.toJson(withId: r.asker == null || r.asker == c.program)));
    }
  }

  /// An answer given before, once more, to the program that asked.
  void _replyAgain(AgentReply r) {
    for (final c in _router.clients.toList()) {
      if (r.asker == c.program) _router.sendTo(c, '/llm/response', frames.pub('/llm/response', r.toJson()));
    }
  }
}
