part of 'app_state.dart';

/// The phone's settings over REST, like smabo-mcu's: [configServer] serves
/// `GET/POST /config` (port 8081, told to the server in `/hello`), and
/// `/phone/config` carries the whole tree to smabo-web (on connect and after
/// every change).
extension AppStateConfig on AppState {
  Map<String, dynamic> phoneConfig() =>
      phoneConfigToJson(settings, httpPort: configServer.boundPort ?? configServer.port);

  /// Apply a partial settings tree (POST /config) through the same setters the
  /// settings screen uses. Returns the paths that were ignored.
  Future<List<String>> applyPhoneConfig(Map<String, dynamic> patch) async {
    final p = parsePhoneConfigPatch(patch,
        expressionNames: [for (final e in settings.expressions) e.name]);
    _configBatch++;
    try {
      for (final MapEntry(key: path, value: v) in p.values.entries) {
        switch (path) {
          case 'sensors.imu.enabled':
            if (v != settings.imuEnabled) toggleImu(v as bool);
          case 'sensors.imu.rate_hz':
            await setImuRate(v as int);
          case 'sensors.gps.enabled':
            if (v != settings.gpsEnabled) await toggleGps(v as bool);
          case 'sensors.camera.enabled':
            if (v != settings.cameraEnabled) await toggleCamera(v as bool);
          case 'sensors.camera.front':
            await setCameraFront(v as bool);
          case 'voice.enabled':
            if (v != settings.voiceEnabled) await toggleVoice(v as bool);
          case 'voice.wake_word':
            await setWakeWord(v as String);
          case 'voice.stt_locale':
            await setSttLocale(v as String);
          case 'voice.send_text':
            await setSendOutside('text', v as bool);
          case 'voice.send_audio':
            await setSendOutside('audio', v as bool);
          case 'sensors.camera.send_results':
            await setSendOutside('results', v as bool);
          case 'sensors.camera.send_video':
            await setSendOutside('video', v as bool);
          case 'odometry.enabled':
            await setOdomEnabled(v as bool);
          case 'odometry.send_odom':
            await setSendOutside('odom', v as bool);
          case 'odometry.send_wheel_vel':
            await setSendOutside('wheel_vel', v as bool);
          case 'speech.tts':
            if (v != settings.ttsEnabled) await toggleTts(v as bool);
          case 'speech.tts_language':
            await setTtsLanguage(v as String);
          case 'speech.bubble':
            if (v != settings.speechBubbleEnabled) await toggleSpeechBubble(v as bool);
          case 'speech.ignore_repeated':
            if (v != settings.ignoreRepeatedSpeech) await toggleIgnoreRepeatedSpeech(v as bool);
          case 'face.auto_hide':
            await setFaceAutoHide(v as bool);
          case 'face.auto_hide_seconds':
            await setFaceAutoHideSeconds(v as int);
          case 'face.expression':
            await setActiveExpressionByName(v as String);
        }
      }
    } finally {
      _configBatch--;
    }
    if (p.values.isNotEmpty) {
      _addLog('⚙️ Settings changed over REST: ${p.values.keys.join(', ')}');
      _publishPhoneConfig();
    }
    return p.ignored;
  }

  /// Persist the settings, then tell smabo-web (one notice per REST patch).
  Future<void> _saveSettings() async {
    await settings.save();
    if (_configBatch == 0) _publishPhoneConfig();
  }

  /// An expression was edited over REST: save, tell smabo-web, redraw (and
  /// refresh the settings screen's preview if it has this one open).
  Future<void> _expressionChanged(int id) async {
    if (_editingExpressionId == id) _previewConfig = settings.expressionById(id).config.copy();
    await _saveSettings();
    _notify();
  }

  void _publishPhoneConfig() {
    if (connections.server.status != WsStatus.connected) return;
    _publishToServer(RosTopics.phoneConfig, {'data': jsonEncode(phoneConfig())});
  }

  Future<void> _startConfigServer() async {
    if (await configServer.start()) {
      _addLog('⚙️ Settings REST API on port ${configServer.boundPort}');
      if (connections.server.status == WsStatus.connected) _sayHello(); // it went out before the port was known
    } else {
      _addLog('⚠️ Settings REST API: port ${configServer.port} is in use');
    }
  }

  void _sayHello() =>
      _publishToServer(RosTopics.hello, RosProtocol.helloMsg(httpPort: configServer.boundPort ?? 0));
}

/// `/face/...` on the settings API: the expressions, edited from smabo-web.
class _FaceRest implements FaceApi {
  _FaceRest(this.app);
  final AppState app;

  @override
  Map<String, dynamic> schema() => faceSchemaJson();

  @override
  Map<String, dynamic> list() => {
        'active': app.settings.activeExpressionId,
        'expressions': [for (final x in app.settings.expressions) expressionToJson(x)],
      };

  FaceExpression? _find(int id) => app.settings.expressions.where((e) => e.id == id).firstOrNull;

  @override
  Future<List<String>?> patch(int id, Map<String, dynamic> patch) async {
    final x = _find(id);
    if (x == null) return null;
    final edited = x.copy();
    final ignored = applyExpressionPatch(edited, patch, taken: app._namesExcept(id));
    x
      ..name = edited.name
      ..config = edited.config.clamped();
    await app._expressionChanged(id);
    return ignored;
  }

  @override
  Future<int?> add({int? copyOf, Map<String, dynamic> patch = const {}}) async {
    final src = copyOf == null ? null : _find(copyOf);
    if (copyOf != null && src == null) return null;
    final id = app._nextExpressionId();
    final taken = app._namesExcept(null);
    final x = FaceExpression(
        id: id,
        name: uniqueExpressionName(src == null ? 'Expression' : '${src.name} (copy)', taken),
        config: src?.config.copy() ?? FaceConfig());
    applyExpressionPatch(x, patch, taken: taken);
    x.config = x.config.clamped();
    app.settings.expressions.add(x);
    await app._expressionChanged(id);
    return id;
  }

  @override
  Future<String?> delete(int id) async {
    if (_find(id) == null) return 'no such expression';
    if (app.settings.expressions.length <= 1) return 'the last expression cannot be deleted';
    await app.deleteExpression(id);
    return null;
  }

  /// Drawn from the live config while the phone's editor has [id] open.
  @override
  Future<List<int>?> preview(int id, int width, int height) async {
    final x = _find(id);
    if (x == null) return null;
    final fc = app._editingExpressionId == id ? app.faceConfig : x.config;
    return app.renderFace(fc, width, height);
  }
}
