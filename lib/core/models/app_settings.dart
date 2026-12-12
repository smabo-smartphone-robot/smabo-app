import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import 'face_config.dart';
import 'face_expression.dart';

/// Persistent application settings.
class AppSettings {
  AppSettings({
    this.sendText = true,
    this.sendAudio = false,
    this.sendResults = true,
    this.sendVideo = false,
    this.odomEnabled = true,
    this.sendOdom = true,
    this.sendWheelVel = false,
    this.language = 'auto',
    this.cameraFront = true,
    this.imuRateHz = 100,
    this.gpsEnabled = false,
    this.imuEnabled = false,
    this.cameraEnabled = false,
    this.voiceEnabled = true,
    this.wakeWord = 'smabo',
    this.ttsLanguage = 'ja-JP',
    this.sttLocaleId = 'ja_JP',
    this.ttsEnabled = true,
    this.speechBubbleEnabled = true,
    this.ignoreRepeatedSpeech = true,
    this.faceAutoHide = true,
    this.faceAutoHideSeconds = 5,
    this.activeExpressionId = 1,
    List<FaceExpression>? expressions,
  }) : expressions = expressions ?? FaceExpression.templates();

  /// What is sent outside the phone (to a program connected as an extension,
  /// e.g. on a PC), any combination:
  /// the text recognised here (`/speech/recognized`),
  bool sendText;

  /// the recorded utterance (`/speech/audio`, for speech recognition there;
  /// not with [sendText]: the utterance is then recorded, not recognised),
  bool sendAudio;

  /// this phone's image processing results (`/vision/detections`, `/vision/markers`),
  bool sendResults;

  /// and the camera video (WebRTC).
  bool sendVideo;

  /// Odometry: the server integrates the ESP32's `/wheel_vel` into `/odom`
  /// (for smabo-web's drive view and outside). Off: no `/odom`; a program
  /// outside can integrate `/wheel_vel` itself (smabo-ros `odom_source:=ros`).
  bool odomEnabled;

  /// What of it is sent outside: the odometry worked out here (`/odom`)
  bool sendOdom;

  /// and the wheel speeds it comes from (`/wheel_vel`).
  bool sendWheelVel;

  /// UI language: 'auto' (follow the phone), 'en' or 'ja' (see I18n).
  String language;


  bool cameraFront; // true = front (selfie) camera, false = back
  int imuRateHz;

  // Default sensor publish state at launch (each is still toggled live).
  bool gpsEnabled;
  bool imuEnabled;
  bool cameraEnabled;

  bool voiceEnabled;
  String wakeWord;
  String ttsLanguage;
  String sttLocaleId;

  /// On the face screen, read aloud (TTS) text received on `/speech/say`.
  bool ttsEnabled;

  /// On the face screen, show text received on `/speech/say` as a speech bubble.
  bool speechBubbleEnabled;

  /// Ignore a `/speech/say` message whose text is identical to the one that was
  /// just spoken (consecutive duplicates). Useful when a detection-driven source
  /// (e.g. AR/QR vision) repeats the same string every frame.
  bool ignoreRepeatedSpeech;

  /// On the face screen, hide all non-face UI (overlays) after a delay.
  bool faceAutoHide;
  int faceAutoHideSeconds;

  /// Saved facial expressions (unique names; see [FaceExpression]).
  List<FaceExpression> expressions;

  /// The currently shown expression (by its internal id). Switchable in
  /// settings and by name via the `/expression` topic.
  int activeExpressionId;

  /// The active expression's config, or the first available.
  FaceConfig get faceConfig => expressionById(activeExpressionId).config;

  /// Lookup by id, falling back to the first entry when not found.
  FaceExpression expressionById(int id) {
    for (final e in expressions) {
      if (e.id == id) return e;
    }
    return expressions.isNotEmpty
        ? expressions.first
        : FaceExpression(id: 1, name: 'Normal', config: FaceConfig());
  }

  /// Lookup by name (ignoring case and surrounding spaces), or null.
  FaceExpression? expressionByName(String name) {
    final k = expressionKey(name);
    for (final e in expressions) {
      if (expressionKey(e.name) == k) return e;
    }
    return null;
  }

  /// The hub's WebSocket port on the phone (smabo-web is served there too).
  /// `--dart-define=SMABO_HUB_PORT=9091` moves it (e.g. the iOS
  /// simulator on a Mac whose :9090 is taken).
  static const hubPort = int.fromEnvironment('SMABO_HUB_PORT', defaultValue: 9090);

  String get serverUrl => 'ws://127.0.0.1:$hubPort';

  AppSettings copy() => AppSettings(
        sendText: sendText,
        sendAudio: sendAudio,
        sendResults: sendResults,
        sendVideo: sendVideo,
        odomEnabled: odomEnabled,
        sendOdom: sendOdom,
        sendWheelVel: sendWheelVel,
        language: language,
        cameraFront: cameraFront,
        imuRateHz: imuRateHz,
        gpsEnabled: gpsEnabled,
        imuEnabled: imuEnabled,
        cameraEnabled: cameraEnabled,
        voiceEnabled: voiceEnabled,
        wakeWord: wakeWord,
        ttsLanguage: ttsLanguage,
        sttLocaleId: sttLocaleId,
        ttsEnabled: ttsEnabled,
        speechBubbleEnabled: speechBubbleEnabled,
        ignoreRepeatedSpeech: ignoreRepeatedSpeech,
        faceAutoHide: faceAutoHide,
        faceAutoHideSeconds: faceAutoHideSeconds,
        activeExpressionId: activeExpressionId,
        expressions: [for (final e in expressions) e.copy()],
      );

  static const _kPrefix = 'smabo.';

  static Future<AppSettings> load() async {
    final p = await SharedPreferences.getInstance();
    String s(String k, String d) => p.getString('$_kPrefix$k') ?? d;
    int i(String k, int d) => p.getInt('$_kPrefix$k') ?? d;
    bool b(String k, bool d) => p.getBool('$_kPrefix$k') ?? d;
    return AppSettings(
      // speechToExtension / cameraToExtension: the earlier either-or settings
      sendText: b('sendText', !b('speechToExtension', false)),
      sendAudio: b('sendAudio', b('speechToExtension', false)),
      sendResults: b('sendResults', true),
      sendVideo: b('sendVideo', b('cameraToExtension', false)),
      odomEnabled: b('odomEnabled', true),
      sendOdom: b('sendOdom', true),
      sendWheelVel: b('sendWheelVel', false),
      language: s('language', 'auto'),
      cameraFront: b('cameraFront', true),
      imuRateHz: i('imuRateHz', 100),
      gpsEnabled: b('gpsEnabled', false),
      imuEnabled: b('imuEnabled', false),
      cameraEnabled: b('cameraEnabled', false),
      voiceEnabled: b('voiceEnabled', true),
      wakeWord: s('wakeWord', 'smabo'),
      ttsLanguage: s('ttsLanguage', 'ja-JP'),
      sttLocaleId: s('sttLocaleId', 'ja_JP'),
      ttsEnabled: b('ttsEnabled', true),
      speechBubbleEnabled: b('speechBubbleEnabled', true),
      ignoreRepeatedSpeech: b('ignoreRepeatedSpeech', true),
      faceAutoHide: b('faceAutoHide', true),
      faceAutoHideSeconds: i('faceAutoHideSeconds', 5),
      activeExpressionId: i('activeExpressionId', 1),
      expressions: _loadExpressions(p),
    );
  }

  static List<FaceExpression> _loadExpressions(SharedPreferences p) {
    final raw = p.getString('${_kPrefix}faceExpressions');
    if (raw != null && raw.isNotEmpty) {
      try {
        final list = (jsonDecode(raw) as List)
            .map((e) =>
                FaceExpression.fromJson((e as Map).cast<String, dynamic>()))
            .toList();
        if (list.isNotEmpty) return withUniqueNames(list);
      } catch (_) {}
    }
    final templates = FaceExpression.templates();
    final legacy = p.getString('${_kPrefix}faceConfig');
    if (legacy != null && legacy.isNotEmpty) {
      templates.first.config = FaceConfig.decode(legacy);
    }
    return templates;
  }

  Future<void> save() async {
    final p = await SharedPreferences.getInstance();
    await p.setBool('${_kPrefix}sendText', sendText);
    await p.setBool('${_kPrefix}sendAudio', sendAudio);
    await p.setBool('${_kPrefix}sendResults', sendResults);
    await p.setBool('${_kPrefix}sendVideo', sendVideo);
    await p.setBool('${_kPrefix}odomEnabled', odomEnabled);
    await p.setBool('${_kPrefix}sendOdom', sendOdom);
    await p.setBool('${_kPrefix}sendWheelVel', sendWheelVel);
    await p.setString('${_kPrefix}language', language);
    await p.setBool('${_kPrefix}cameraFront', cameraFront);
    await p.setInt('${_kPrefix}imuRateHz', imuRateHz);
    await p.setBool('${_kPrefix}gpsEnabled', gpsEnabled);
    await p.setBool('${_kPrefix}imuEnabled', imuEnabled);
    await p.setBool('${_kPrefix}cameraEnabled', cameraEnabled);
    await p.setBool('${_kPrefix}voiceEnabled', voiceEnabled);
    await p.setString('${_kPrefix}wakeWord', wakeWord);
    await p.setString('${_kPrefix}ttsLanguage', ttsLanguage);
    await p.setString('${_kPrefix}sttLocaleId', sttLocaleId);
    await p.setBool('${_kPrefix}ttsEnabled', ttsEnabled);
    await p.setBool('${_kPrefix}speechBubbleEnabled', speechBubbleEnabled);
    await p.setBool('${_kPrefix}ignoreRepeatedSpeech', ignoreRepeatedSpeech);
    await p.setBool('${_kPrefix}faceAutoHide', faceAutoHide);
    await p.setInt('${_kPrefix}faceAutoHideSeconds', faceAutoHideSeconds);
    await p.setInt('${_kPrefix}activeExpressionId', activeExpressionId);
    await p.setString('${_kPrefix}faceExpressions',
        jsonEncode([for (final e in expressions) e.toJson()]));
  }
}
