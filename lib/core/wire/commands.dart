import 'dart:convert' show base64Encode;

/// Commands with a result (protocol.json `commands`).
///
/// A command (`/speech/say`, `/robot_face/expression`) has an id and its arguments; the
/// app answers on the result topic (`/speech/say/result`,
/// `/robot_face/expression/result`) with a smabo_interfaces/CommandResult. The statuses follow ROS 2 actions.
class CommandTopics {
  static const sayResult = '/speech/say/result';
  static const expressionResult = '/robot_face/expression/result';

  /// The server's LLM asks for a photo; the answer stays in the server.
  static const snapshot = '/camera/snapshot';
  static const snapshotResult = '/camera/snapshot/result';

  /// The robot's cameras: the app tells its own ([phoneCamera]).
  static const cameras = '/cameras';
}

/// The name of the phone's camera in `/cameras`.
const phoneCamera = 'phone';

/// `/cameras` (smabo_interfaces/Cameras): the phone's camera, fixed to the
/// robot and looking forward, [hfovDeg] wide (the image processing's setting).
Map<String, dynamic> phoneCameras(double hfovDeg) => {
      'cameras': [
        {'name': phoneCamera, 'parent': 'base_link', 'hfov': hfovDeg * 3.141592653589793 / 180},
      ],
    };

/// Whether a `/camera/snapshot` asks for the phone's camera (no camera named, or `phone`).
bool asksPhoneCamera(Map<String, dynamic> msg) {
  final c = msg['camera'];
  return c == null || c == '' || c == phoneCamera;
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

  /// The goal in a message, or null when it has no id.
  static CommandGoal? parse(Map<String, dynamic> msg) {
    final id = msg['id'];
    return id is String && id.isNotEmpty ? CommandGoal(id, msg) : null;
  }

  String text(String key) {
    final v = args[key];
    return v is String ? v : '';
  }
}

/// The result message for [id].
Map<String, dynamic> commandResult(String id, String status, [String? reason]) =>
    {'id': id, 'status': status, 'reason': ?reason};

/// The photo ([jpeg]) answering the `/camera/snapshot` goal [id].
Map<String, dynamic> snapshotResult(String id, List<int> jpeg) => {
      'id': id,
      'status': CommandStatus.succeeded,
      'mime': 'image/jpeg',
      'data': base64Encode(jpeg),
    };

/// Why [text] is not read aloud, or null when it is.
String? sayRejection(String text,
    {required bool ttsEnabled, required bool ignoreRepeated, required String lastText}) {
  if (text.trim().isEmpty) return CommandReason.empty;
  if (ignoreRepeated && text == lastText) return CommandReason.repeated;
  if (!ttsEnabled) return CommandReason.ttsOff;
  return null;
}
