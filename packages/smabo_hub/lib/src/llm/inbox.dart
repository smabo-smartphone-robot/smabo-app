/// `/llm/prompt`: text an extension says to the conversation host.
///
/// With an id:
///   * the answer (`/llm/response`) carries it, to the program that asked
///   * the same id from the same program is not answered again, while it is
///     being answered and for [rememberFor] after: the same reply is sent once
///     more instead. To ask again, use a new id.
/// A request that was turned away (the LLM off, too many at once) may be sent
/// again with its id. Without an id every text is answered.
library;

import '../frames.dart' as frames;
import 'agent.dart';

class LlmInput {
  LlmInput(this.text, [this.id]);
  final String text;
  final String? id;

  /// A smabo_interfaces/LlmPrompt message; null when it has no text field.
  static LlmInput? parse(Map<String, dynamic> msg) =>
      msg['text'] is String ? LlmInput(msg['text'] as String, frames.textOf(msg, 'id')) : null;
}

class _Asked {
  AgentReply? reply; // null while it is being answered
  DateTime? at;
}

class LlmInbox {
  LlmInbox(this.agent, {required this.log, required this.resend, DateTime Function()? now}) : _now = now ?? DateTime.now;
  final Agent agent;
  final void Function(String) log;

  /// Sends an answer given before once more, to its [AgentReply.asker] only.
  void Function(AgentReply) resend;
  final DateTime Function() _now;

  static const rememberFor = Duration(seconds: 60);
  final Map<(Object, String), _Asked> _asked = {};

  /// [input] came from [asker] (the same object or an equal one for the same program).
  Future<void> take(Object asker, LlmInput input) async {
    final id = input.id;
    if (id == null) {
      await agent.hear(input.text, via: 'text');
      return;
    }
    final now = _now();
    _asked.removeWhere((_, a) => a.at != null && now.difference(a.at!) > rememberFor);
    final before = _asked[(asker, id)];
    if (before != null) {
      log('llm: "$id" came again; not answered again');
      final r = before.reply;
      if (r != null) resend(r);
      return;
    }
    final entry = _asked[(asker, id)] = _Asked();
    final r = await agent.hear(input.text, via: 'text', id: id, asker: asker);
    if (r == null || !r.taken) {
      _asked.remove((asker, id));
    } else {
      entry
        ..reply = r
        ..at = _now();
    }
  }
}
