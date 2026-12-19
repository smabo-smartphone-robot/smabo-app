import 'dart:convert';

/// Commands with a result (protocol.json `commands`).
///
/// A command (`/speech/say`, `/expression`) is a std_msgs/String whose
/// data is JSON `{"id": ..., <args>}`; the app answers on the result topic
/// (`/speech/say/result`, `/expression/result`) with
/// `{"id", "status", "reason"?}`. The statuses follow ROS 2 actions.
class CommandTopics {
  static const sayResult = '/speech/say/result';
  static const expressionResult = '/expression/result';

  /// The hub's LLM asks for a photo; the answer stays in the hub.
  static const snapshot = '/camera/snapshot';
  static const snapshotResult = '/camera/snapshot/result';
}

class CommandStatus {
  static const accepted = 'accepted';
  static const succeeded = 'succeeded';
  static const aborted = 'aborted';
  static const rejected = 'rejected';
}

/// Why a command was rejected or aborted.
class CommandReason {
  static const empty = 'empty';
  static const ttsOff = 'tts_off';
  static const repeated = 'repeated';
  static const preempted = 'preempted';
  static const stopped = 'stopped';
  static const unknownName = 'unknown_name';
  static const cameraOff = 'camera_off';
}

/// A parsed goal: its id and arguments.
class CommandGoal {
  CommandGoal(this.id, this.args);
  final String id;
  final Map<String, dynamic> args;

  /// The goal in a std_msgs/String message, or null when it is not one.
  static CommandGoal? parse(Map<String, dynamic> msg) {
    final data = msg['data'];
    if (data is! String) return null;
    Object? j;
    try {
      j = jsonDecode(data);
    } on FormatException {
      return null;
    }
    if (j is! Map) return null;
    final id = j['id'];
    if (id is! String || id.isEmpty) return null;
    return CommandGoal(id, j.cast<String, dynamic>());
  }

  String text(String key) {
    final v = args[key];
    return v is String ? v : '';
  }
}

/// The result message for [id].
Map<String, dynamic> commandResult(String id, String status, [String? reason]) => {
      'data': jsonEncode({'id': id, 'status': status, 'reason': ?reason}),
    };

/// The photo ([jpeg]) answering the `/camera/snapshot` goal [id].
Map<String, dynamic> snapshotResult(String id, List<int> jpeg) => {
      'data': jsonEncode({
        'id': id,
        'status': CommandStatus.succeeded,
        'mime': 'image/jpeg',
        'data': base64Encode(jpeg),
      }),
    };

/// Why [text] is not read aloud, or null when it is.
String? sayRejection(String text,
    {required bool ttsEnabled, required bool ignoreRepeated, required String lastText}) {
  if (text.trim().isEmpty) return CommandReason.empty;
  if (ignoreRepeated && text == lastText) return CommandReason.repeated;
  if (!ttsEnabled) return CommandReason.ttsOff;
  return null;
}
