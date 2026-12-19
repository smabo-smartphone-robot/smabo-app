import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../core/connection/connection_manager.dart';
import '../core/models/app_mode.dart';
import '../core/models/app_settings.dart';
import '../core/models/face_config.dart';
import '../core/models/face_expression.dart';
import '../core/models/face_schema.dart';
import '../core/models/phone_config.dart';
import '../core/vision/snapshot.dart';
import '../core/wire/commands.dart';
import '../core/wire/ros_compat.dart';
import '../core/wire/ws_client.dart';
import '../services/config_server.dart';
import '../services/hub_service.dart';
import '../services/sensor_service.dart';
import '../services/vision_service.dart';
import '../services/webrtc_service.dart';
import '../services/speech_service.dart';
import '../services/tts_service.dart';
import '../ui/face/face_render.dart';

part 'app_state_config.dart';
part 'app_state_expressions.dart';

/// Central application state: wires the server connection, services and UI.
///
/// Routing summary:
///   - Eye-follow target, speech and sensors → [connections.server].
class AppState extends ChangeNotifier {
  AppState() {
    connections = ConnectionManager();
    hub = HubService(log: _addLog, onChange: _notify)
      ..onLlmChanged = () {
        _applySpeechRoute();
        notifyListeners();
      };
    sensors = SensorService(_publishToServer);
    webrtc = WebRtcService(_publishToServer, onChange: _notify);
    vision = VisionService(
      publish: _publishToServer,
      captureFrame: webrtc.captureFrame,
      onLookAt: _applyLookAt,
      onSay: _say,
      log: _addLog,
    );
    speech = SpeechService();
    tts = TtsService();
    configServer = ConfigServer(
      read: phoneConfig,
      write: applyPhoneConfig,
      face: _FaceRest(this),
    );
  }


  late final ConnectionManager connections;

  /// The hub on this phone (ESP32 and browsers connect here); see hub_service.dart.
  late final HubService hub;
  late final SensorService sensors;
  late final WebRtcService webrtc;

  /// The app's own image processing (face / colour / ArUco / QR + tracking).
  late final VisionService vision;
  late final SpeechService speech;
  late final TtsService tts;

  /// The phone's REST settings API (`GET/POST /config` on port 8081).
  late final ConfigServer configServer;

  // Announcing it: see app_state_config.dart.
  String? _configUrl;
  Timer? _configUrlTimer;
  int _configBatch = 0;

  AppSettings settings = AppSettings();

  // Whether the non-face overlays (status bar, sensor toggles, settings button,
  // eye-mode chip, voice text) are shown. They auto-hide after
  // [AppSettings.faceAutoHideSeconds] when [faceAutoHide] is on.
  bool _chromeVisible = true;
  bool get chromeVisible => _chromeVisible;
  Timer? _chromeHideTimer;

  EyeMode _eyeMode = EyeMode.random;
  EyeMode get eyeMode => _eyeMode;

  GazeTarget? _gazeTarget;
  GazeTarget? get gazeTarget => _gazeTarget;

  VoiceState _voiceState = VoiceState.idle;
  VoiceState get voiceState => _voiceState;

  /// Increments once per wake-word detection — a pulse the face uses to hold
  /// its reaction for a fixed time, independent of how briefly recognition runs.
  int _wakeCount = 0;
  int get wakeCount => _wakeCount;
  String _lastPartial = '';
  String get lastPartial => _lastPartial;

  /// Text currently shown in the face speech bubble (empty = no bubble). Set
  /// from `/speech/say` when [AppSettings.speechBubbleEnabled] is on, and
  /// cleared automatically after a short, length-based hold.
  String _bubbleText = '';
  String get bubbleText => _bubbleText;
  Timer? _bubbleTimer;

  /// Last text spoken/shown from `/speech/say`, used to drop consecutive
  /// duplicates when [AppSettings.ignoreRepeatedSpeech] is on.
  String _lastSpokenText = '';

  /// Face appearance. While an expression is being edited in the settings
  /// screen, [_previewConfig] (live, unsaved) takes precedence so the preview
  /// reflects the in-progress edit; otherwise the active expression's config
  /// is shown.
  FaceConfig get faceConfig => _previewConfig ?? settings.faceConfig;

  // Expression editing (settings screen): which expression is open and its
  // live, not-yet-committed config.
  int? _editingExpressionId;
  FaceConfig? _previewConfig;

  List<FaceExpression> get expressions => settings.expressions;
  int get activeExpressionId => settings.activeExpressionId;
  FaceExpression expressionById(int id) => settings.expressionById(id);

  final List<String> _log = [];
  List<String> get log => List.unmodifiable(_log);

  // Transient connect/disconnect notifications for the UI to display.
  final _connEventController = StreamController<String>.broadcast();
  Stream<String> get connectionEvents => _connEventController.stream;
  WsStatus _prevServerStatus = WsStatus.disconnected;

  final List<StreamSubscription> _subs = [];

  // ------------------------------------------------------------------ init
  Future<void> init() async {
    settings = await AppSettings.load();
    await tts.init(settings.ttsLanguage);
    await vision.load();

    // Server inbound: look_at (eye follow), speech/say (TTS), expression.
    _subs.add(connections.server.messages.listen(_onServerMessage));
    _subs.add(connections.server.statusStream.listen(_onConnStatus));
    _subs.add(connections.server.notices.listen(_addLog));

    // Speech pipeline.
    _subs.add(speech.stateStream.listen((s) {
      _voiceState = s;
      notifyListeners();
    }));
    _subs.add(speech.onPartial.listen((p) {
      _lastPartial = p;
      notifyListeners();
    }));
    _subs.add(speech.onAudio.listen(_onSpeechAudio));
    _subs.add(speech.onRecognized.listen(_onSpeechRecognized));
    _subs.add(speech.debug.listen((m) => _addLog('🗣 $m')));
    _subs.add(speech.onWake.listen((_) {
      _wakeCount++;
      notifyListeners();
    }));

    _applyOdom();
    await hub.start();
    _applySpeechRoute(); // the LLM settings were read as the hub started
    connections.applySettings(settings);
    await _startConfigServer();
    await _initVoice();
    _applyDefaultSensors();
    _refreshChrome();
    notifyListeners();
  }

  Future<void> _initVoice() async {
    if (settings.voiceEnabled) await _enableVoice();
  }

  /// Lazily initialise STT (requesting the mic permission only when voice is
  /// actually wanted) and start the wake-word loop.
  Future<void> _enableVoice() async {
    if (!speech.isAvailable) {
      final ok = await speech.init(
        wakeWord: settings.wakeWord,
        localeId: settings.sttLocaleId,
      );
      if (!ok) return;
    }
    await speech.start();
  }

  bool get voiceEnabled => settings.voiceEnabled;

  Future<void> toggleVoice(bool on) async {
    settings.voiceEnabled = on;
    await _saveSettings();
    if (on) {
      await _enableVoice();
    } else {
      await speech.stop();
    }
    notifyListeners();
  }

  /// Persist a changed wake word immediately (no reconnect needed) and apply it
  /// to the running recogniser, so it survives leaving the settings screen.
  Future<void> setWakeWord(String word) async {
    final w = word.trim();
    if (w.isEmpty || w == settings.wakeWord) return;
    settings.wakeWord = w;
    await _saveSettings();
    speech.updateConfig(wakeWord: w);
    notifyListeners();
  }

  /// Persist + apply the IMU publish rate (restarts the stream when running).
  Future<void> setImuRate(int hz) async {
    if (hz <= 0 || hz == settings.imuRateHz) return;
    settings.imuRateHz = hz;
    await _saveSettings();
    if (sensors.imuOn) sensors.startImu(rateHz: hz);
    notifyListeners();
  }

  /// Persist + apply the TTS language immediately.
  Future<void> setTtsLanguage(String lang) async {
    if (lang.isEmpty || lang == settings.ttsLanguage) return;
    settings.ttsLanguage = lang;
    await _saveSettings();
    await tts.setLanguage(lang);
    notifyListeners();
  }

  /// Persist + apply the speech-recognition locale immediately.
  Future<void> setSttLocale(String locale) async {
    if (locale.isEmpty || locale == settings.sttLocaleId) return;
    settings.sttLocaleId = locale;
    await _saveSettings();
    speech.updateConfig(localeId: locale);
    notifyListeners();
  }

  bool get ttsEnabled => settings.ttsEnabled;
  bool get speechBubbleEnabled => settings.speechBubbleEnabled;

  Future<void> toggleTts(bool on) async {
    settings.ttsEnabled = on;
    await _saveSettings();
    if (!on) {
      await tts.stop();
      _abortSayGoal();
    }
    notifyListeners();
  }

  Future<void> toggleSpeechBubble(bool on) async {
    settings.speechBubbleEnabled = on;
    await _saveSettings();
    if (!on) _clearBubble();
    notifyListeners();
  }

  Future<void> toggleIgnoreRepeatedSpeech(bool on) async {
    settings.ignoreRepeatedSpeech = on;
    await _saveSettings();
    notifyListeners();
  }

  void _showBubble(String text) {
    _bubbleText = text.trim();
    _bubbleTimer?.cancel();
    final seconds = (2.5 + _bubbleText.length * 0.18).clamp(2.5, 15.0);
    _bubbleTimer = Timer(
      Duration(milliseconds: (seconds * 1000).round()),
      () {
        _bubbleText = '';
        notifyListeners();
      },
    );
    notifyListeners();
  }

  void _clearBubble() {
    _bubbleTimer?.cancel();
    if (_bubbleText.isNotEmpty) {
      _bubbleText = '';
      notifyListeners();
    }
  }

  void _applyDefaultSensors() {
    if (settings.imuEnabled) sensors.startImu(rateHz: settings.imuRateHz);
    if (settings.gpsEnabled) sensors.startGps();
    if (settings.cameraEnabled) {
      webrtc.start(settings).then((_) => vision.setCameraOn(webrtc.isActive));
    }
  }

  // --------------------------------------------------------------- routing
  /// Publish with the `/app` source prefix; the server strips it and delivers
  /// the canonical topic name.
  void _publishToServer(String topic, Map<String, dynamic> msg) {
    connections.server.publish('${RosProtocol.sourcePrefix}$topic', msg);
  }

  /// On every (re)connect: advertise what we publish, subscribe to what we read
  /// (the server's rosbridge handshake).
  void _serverHandshake() {
    final server = connections.server;
    RosProtocol.publish.forEach(
        (topic, type) => server.advertise('${RosProtocol.sourcePrefix}$topic', type));
    RosProtocol.subscribe.forEach(server.subscribe);
    _publishToServer(RosTopics.hello, RosProtocol.helloMsg());
    vision.announceConfig();
  }

  /// Set when the server speaks another protocol number (shown in the status bar).
  String? _protocolWarning;
  String? get protocolWarning => _protocolWarning;

  void _onServerMessage(WireMessage m) {
    switch (m.topic) {
      case RosTopics.lookAt:
        _applyLookAt(m.msg);
        break;
      case RosTopics.speechSay:
        final goal = CommandGoal.parse(m.msg);
        if (goal != null) _sayWithResult(goal.text('text'), goal.id);
        break;
      case '/vision/config':
        vision.handleConfig(m.msg);
        break;
      case '/joints':
        vision.handleJoints(m.msg);
        break;
      case '/joint_states':
        vision.handleJointStates(m.msg);
        break;
      case RosTopics.faceExpression:
        final goal = CommandGoal.parse(m.msg);
        if (goal != null) _setExpressionWithResult(goal.text('name'), goal.id);
        break;
      case CommandTopics.snapshot:
        final goal = CommandGoal.parse(m.msg);
        if (goal != null) _takeSnapshot(goal.id);
        break;
      case '/webrtc/answer':
        webrtc.handleAnswer(m.msg);
        break;
      case '/webrtc/preview':
        webrtc.handlePreview(m.msg);
        break;
      case '/webrtc/web_answer':
        webrtc.handleWebAnswer(m.msg);
        break;
      case '/webrtc/web_ice':
        webrtc.handleWebIce(m.msg);
        break;
      case RosTopics.serverInfo:
        _setExtensionConnected(RosProtocol.serverInfoExtension(m.msg));
        final warning = RosProtocol.serverInfoWarning(m.msg);
        if (warning != _protocolWarning) {
          _protocolWarning = warning;
          if (warning != null) _addLog('⚠️ $warning');
          notifyListeners();
        }
        break;
      default:
        break;
    }
  }

  /// `/look_at` (from an extension, or the app's own vision): move the gaze.
  void _applyLookAt(Map<String, dynamic> msg) {
    final g = RosMessages.parseLookAt(msg);
    if (g != null && _eyeMode == EyeMode.follow) {
      _gazeTarget = g;
      notifyListeners();
    }
  }

  /// Vision's `speak`: TTS and the speech bubble, with no result.
  void _say(String text) => _sayWithResult(text, null);

  /// The `/speech/say` goal being read aloud (its result is still to come).
  String? _sayGoalId;

  /// TTS and the speech bubble; with a goal [id], the result goes to
  /// `/speech/say/result` (see commands.dart).
  void _sayWithResult(String text, String? id) {
    void result(String goal, String status, [String? reason]) =>
        _publishToServer(CommandTopics.sayResult, commandResult(goal, status, reason));
    // Drop a string identical to the previous one when enabled (e.g. a
    // vision source repeating the same AR/QR text every frame).
    final rejected = sayRejection(text,
        ttsEnabled: settings.ttsEnabled,
        ignoreRepeated: settings.ignoreRepeatedSpeech,
        lastText: _lastSpokenText);
    if (rejected == CommandReason.empty || rejected == CommandReason.repeated) {
      if (id != null) result(id, CommandStatus.rejected, rejected);
      return;
    }
    _lastSpokenText = text;
    if (settings.speechBubbleEnabled) _showBubble(text);
    if (rejected != null) {
      if (id != null) result(id, CommandStatus.rejected, rejected); // TTS is off
      return;
    }
    // A new utterance interrupts the current one.
    final previous = _sayGoalId;
    if (previous != null) result(previous, CommandStatus.aborted, CommandReason.preempted);
    _sayGoalId = id;
    if (id != null) result(id, CommandStatus.accepted);
    tts.speak(text).then((finished) {
      if (id != null && _sayGoalId == id) {
        _sayGoalId = null;
        finished
            ? result(id, CommandStatus.succeeded)
            : result(id, CommandStatus.aborted, CommandReason.stopped);
      }
    });
  }

  /// TTS was stopped (turned off): the utterance being read is not finished.
  void _abortSayGoal() {
    final id = _sayGoalId;
    if (id == null) return;
    _sayGoalId = null;
    _publishToServer(CommandTopics.sayResult,
        commandResult(id, CommandStatus.aborted, CommandReason.stopped));
  }

  /// `/expression`: switch the face; the result goes to `/expression/result`.
  void _setExpressionWithResult(String name, String? id) {
    void result(String status, [String? reason]) {
      if (id != null) {
        _publishToServer(CommandTopics.expressionResult, commandResult(id, status, reason));
      }
    }
    if (name.trim().isEmpty) {
      result(CommandStatus.rejected, CommandReason.empty);
      return;
    }
    if (settings.expressionByName(name) == null) {
      _addLog('⚠️ Unknown expression: "$name" (ignored)');
      result(CommandStatus.rejected, CommandReason.unknownName);
      return;
    }
    setActiveExpressionByName(name);
    result(CommandStatus.succeeded);
  }

  /// `/camera/snapshot`: one photo for the hub's LLM, while the camera is on.
  Future<void> _takeSnapshot(String id) async {
    void fail(String status, String reason) =>
        _publishToServer(CommandTopics.snapshotResult, commandResult(id, status, reason));
    if (!webrtc.isActive) return fail(CommandStatus.rejected, CommandReason.cameraOff);
    try {
      final still = await webrtc.captureFrame();
      final jpeg = still == null ? null : await snapshotInBackground(still);
      if (jpeg == null) return fail(CommandStatus.aborted, 'no picture came from the camera');
      _addLog('📷 A photo was taken for the LLM');
      _publishToServer(CommandTopics.snapshotResult, snapshotResult(id, jpeg));
    } catch (e) {
      _addLog('⚠️ camera: $e');
      fail(CommandStatus.aborted, 'the photo could not be taken');
    }
  }

  /// Whether a program outside the phone (an extension, e.g. smabo-ros) is
  /// connected (from `/server/info`).
  bool _extConnected = false;
  bool get extensionConnected => _extConnected;

  void _setExtensionConnected(bool on) {
    if (on == _extConnected) return;
    _extConnected = on;
    _addLog(on ? '🧩 Extension connected' : '🧩 Extension disconnected');
    _applyCameraRoute();
    _applySpeechRoute();
    notifyListeners();
  }

  /// Speech is recognised here, or recorded instead when the audio goes
  /// outside (the mic serves one at a time; with the text too, the recording
  /// is recognised afterwards). The text goes outside unless withheld at the hub.
  ///
  /// The LLM's speech source (smabo-web's Config tab) records too: `api` (the
  /// hub sends the recording to a transcription API) and `extension` (an
  /// extension recognises it, so the recording goes to it even without
  /// [AppSettings.sendAudio]).
  void _applySpeechRoute() {
    final stt = hub.llmStt;
    speech.recordAudio = (settings.sendAudio && _extConnected) || stt == 'api' || (stt == 'extension' && _extConnected);
    speech.recognizeRecording = settings.sendText;
    _applyWithheld();
  }

  /// The video goes outside only when chosen (and something is there).
  void _applyCameraRoute() {
    webrtc.setExtensionConnected(settings.sendVideo && _extConnected);
    _applyWithheld();
  }

  void _applyWithheld() => hub.extWithheld = {
        if (!settings.sendText) '/speech/recognized',
        if (!settings.sendAudio && hub.llmStt != 'extension') '/speech/audio',
        if (!settings.sendResults) ...['/vision/detections', '/vision/markers'],
        if (!settings.sendOdom) '/odom',
        if (!settings.sendWheelVel) '/wheel_vel',
      };

  /// Whether the server works out the odometry (`/odom`) from `/wheel_vel`.
  void _applyOdom() => hub.odomEnabled = settings.odomEnabled;

  Future<void> setOdomEnabled(bool on) async {
    if (on == settings.odomEnabled) return;
    settings.odomEnabled = on;
    await _saveSettings();
    _applyOdom();
    _addLog(on ? '🧭 Odometry on' : '🧭 Odometry off');
    notifyListeners();
  }

  /// What is sent outside: 'text', 'audio', 'results', 'video', 'odom' or 'wheel_vel'.
  Future<void> setSendOutside(String what, bool on) async {
    switch (what) {
      // both may be on: the recording is then also recognised (Android 13+)
      case 'text':
        settings.sendText = on;
      case 'audio':
        settings.sendAudio = on;
      case 'results':
        settings.sendResults = on;
      case 'video':
        settings.sendVideo = on;
      case 'odom':
        settings.sendOdom = on;
      case 'wheel_vel':
        settings.sendWheelVel = on;
      default:
        return;
    }
    await _saveSettings();
    _applySpeechRoute();
    _applyCameraRoute();
    notifyListeners();
  }

  /// The phone recognised an utterance after the wake word.
  void _onSpeechRecognized(String text) {
    _publishToServer('/speech/recognized', {'data': text});
  }

  /// A recorded utterance (base64 WAV) for speech recognition outside the
  /// phone: an extension's (with [AppSettings.sendAudio] while one is
  /// connected, or the LLM's speech source `extension`) or the hub's
  /// transcription API (the LLM's speech source `api`).
  ///
  /// Shape is smabo_interfaces/SpeechAudio (the hub adds the id when the LLM
  /// waits for the text); over rosbridge a
  /// uint8[] is a base64 string. The WAV header is self-describing (format /
  /// sample rate / channels), so no extra fields are needed.
  void _onSpeechAudio(String base64Wav) {
    _addLog('🎤 Sending recorded audio (${base64Wav.length} B)');
    _publishToServer(RosTopics.speechAudio, {'data': base64Wav});
  }

  bool get llmEnabled => hub.llmEnabled;

  /// Turn the LLM on or off; why it could not be, or null ([HubService.setLlmEnabled]).
  Future<String?> setLlmEnabled(bool on) => hub.setLlmEnabled(on);

  /// Manually start command capture (skips the wake word) — wired to the
  /// face screen's talk button, a fallback when the spoken trigger misses.
  void startVoiceCapture() {
    if (!settings.voiceEnabled) return;
    speech.triggerRecognition();
  }

  /// notifyListeners for the extension parts of this class (it is @protected).
  void _notify() => notifyListeners();

  // ------------------------------------------------------------ chrome (UI)
  void pokeChrome() {
    if (!_chromeVisible) {
      _chromeVisible = true;
      notifyListeners();
    }
    _scheduleChromeHide();
  }

  void _scheduleChromeHide() {
    _chromeHideTimer?.cancel();
    if (settings.faceAutoHide) {
      _chromeHideTimer = Timer(
        Duration(seconds: settings.faceAutoHideSeconds.clamp(1, 3600)),
        () {
          _chromeVisible = false;
          notifyListeners();
        },
      );
    }
  }

  void _refreshChrome() {
    if (settings.faceAutoHide) {
      _scheduleChromeHide();
    } else {
      _chromeHideTimer?.cancel();
      if (!_chromeVisible) {
        _chromeVisible = true;
        notifyListeners();
      }
    }
  }

  // ----------------------------------------------------------------- modes
  void setEyeMode(EyeMode m) {
    _eyeMode = m;
    notifyListeners();
  }

  // -------------------------------------------------------------- sensors
  void toggleImu(bool on) {
    if (on) {
      sensors.startImu(rateHz: settings.imuRateHz);
    } else {
      sensors.stopImu();
    }
    settings.imuEnabled = on;
    _saveSettings();
    notifyListeners();
  }

  Future<void> toggleGps(bool on) async {
    if (on) {
      final ok = await sensors.startGps();
      settings.gpsEnabled = ok;
      if (!ok) _addLog('⚠️ GPS: permission or location service disabled');
    } else {
      sensors.stopGps();
      settings.gpsEnabled = false;
    }
    _saveSettings();
    notifyListeners();
  }

  Future<void> setCameraFront(bool front) async {
    if (settings.cameraFront == front) return;
    settings.cameraFront = front;
    await _saveSettings();
    final wasActive = webrtc.isActive;
    await webrtc.stop();
    if (wasActive) await webrtc.start(settings);
    vision.setCameraOn(webrtc.isActive);
    notifyListeners();
  }

  Future<void> toggleCamera(bool on) async {
    if (on) {
      await webrtc.start(settings);
      settings.cameraEnabled = true;
    } else {
      await webrtc.stop();
      settings.cameraEnabled = false;
    }
    vision.setCameraOn(webrtc.isActive);
    _saveSettings();
    notifyListeners();
  }

  // ------------------------------------------------------------- settings
  Future<void> setFaceAutoHide(bool on) async {
    if (settings.faceAutoHide == on) return;
    settings.faceAutoHide = on;
    await _saveSettings();
    _refreshChrome();
    notifyListeners();
  }

  Future<void> setFaceAutoHideSeconds(int seconds) async {
    final s = seconds.clamp(1, 3600);
    if (settings.faceAutoHideSeconds == s) return;
    settings.faceAutoHideSeconds = s;
    await _saveSettings();
    _refreshChrome();
    notifyListeners();
  }

  Future<void> updateSettings(AppSettings newSettings) async {
    final reconnect = newSettings.serverUrl != settings.serverUrl;
    settings = newSettings;
    await _saveSettings();
    await tts.setLanguage(settings.ttsLanguage);
    speech.updateConfig(
      wakeWord: settings.wakeWord,
      localeId: settings.sttLocaleId,
    );
    _applySpeechRoute();
    _applyCameraRoute();
    _applyOdom();
    await hub.start();
    if (reconnect) connections.applySettings(settings);
    _refreshChrome();
    notifyListeners();
  }

  // ------------------------------------------------- connection events
  void _onConnStatus(WsStatus s) {
    if (s != _prevServerStatus) {
      if (s == WsStatus.connected) {
        // The app's own link to the hub on this phone (over 127.0.0.1):
        // internal, so nothing is shown. The status bar shows who is
        // connected to the hub instead.
        _serverHandshake();
        _announceConfig();
        // Reconnected: the extension's camera peer is offered again once
        // /server/info says an extension is there.
      } else if (_prevServerStatus == WsStatus.connected &&
          (s == WsStatus.error || s == WsStatus.disconnected)) {
        _configUrl = null; // the network may change before the next connect
        _setExtensionConnected(false);
      }
    }
    _prevServerStatus = s;
    notifyListeners();
  }

  // ------------------------------------------------------------------- log
  void _addLog(String line) {
    _log.insert(0, '${DateTime.now().toIso8601String().substring(11, 19)}  $line');
    if (kDebugMode) debugPrint('smabo: $line'); // adb logcat -s flutter
    if (_log.length > 100) _log.removeLast();
    notifyListeners();
  }

  @override
  void dispose() {
    _chromeHideTimer?.cancel();
    _bubbleTimer?.cancel();
    _configUrlTimer?.cancel();
    configServer.stop();
    for (final s in _subs) {
      s.cancel();
    }
    speech.dispose();
    sensors.dispose();
    vision.dispose();
    webrtc.dispose();
    connections.dispose();
    hub.stop();
    _connEventController.close();
    super.dispose();
  }
}
