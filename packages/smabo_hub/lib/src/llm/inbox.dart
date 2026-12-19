/// `/llm/input`: text an extension says to the conversation host.
///
/// The data is the text as it is, or JSON `{"id", "text"}`. With an id:
///   * the answer (`/llm/reply`) carries it, to the program that asked
///   * the same id from the same program is not answered again, while it is
///     being answered and for [rememberFor] after: the same reply is sent once
///     more instead. To ask again, use a new id.
/// A request that was turned away (the LLM off, too many at once) may be sent
/// again with its id. Without an id every text is answered.
library;

import 'dart:convert';

import 'agent.dart';

class LlmInput {
  LlmInput(this.text, [this.id]);
  final String text;
  final String? id;

  static LlmInput parse(String data) {
    if (data.trimLeft().startsWith('{')) {
      try {
        final j = jsonDecode(data);
        if (j is Map && j['text'] is String) {
          final id = j['id'];
          return LlmInput(j['text'] as String, id is String && id.isNotEmpty ? id : null);
        }
      } on FormatException {
        // not JSON: the text itself
      }
    }
    return LlmInput(data);
  }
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

  /// [data] came from [asker] (the same object or an equal one for the same program).
  Future<void> take(Object asker, String data) async {
    final input = LlmInput.parse(data);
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
