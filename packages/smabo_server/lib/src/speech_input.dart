/// Speech recognition: where what is said to the phone becomes text, whoever
/// reads it. It does not depend on the LLM: the text goes out as
/// `/speech_to_text`, and the conversation host gets it as well while it is
/// on (server.dart).
///
///   phone      the phone's own recogniser (free; the default)
///   api        the server sends the recording (`/speech/audio`) to a transcription
///              API ([Transcriber])
///   extension  a program connected as an extension recognises the recording and
///              answers `/speech_to_text` with its id
///
/// Only that source's text reaches the conversation host, so one utterance is
/// never answered twice. The language is the phone's setting (`voice.stt_locale`).
///
///   GET  /speech/config   the settings (the API key only as `api_key_set` and
///                         its last 4 characters, `api_key_hint`)
///   POST /speech/config   change some of them → the settings
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'llm/http_json.dart';
import 'llm/llm_client.dart' show LlmError;
import 'llm/stt.dart';

const speechSources = ['phone', 'api', 'extension'];

class SpeechConfig {
  /// One of [speechSources].
  String source = 'phone';

  /// The transcription API (with [source] `api`), e.g. https://api.openai.com/v1.
  String url = '';
  String model = '';

  /// Never sent back out (see [toJson]).
  String apiKey = '';

  /// Why speech cannot be recognised as set, or null.
  String? get problem => source == 'api' && url.trim().isEmpty ? 'no speech-to-text address' : null;

  Map<String, dynamic> toJson() => {
        'source': source,
        'url': url,
        'model': model,
        'api_key_set': apiKey.isNotEmpty,
        'api_key_hint': keyHint(apiKey),
      };

  /// For saving, next to the LLM's settings; the names an earlier version
  /// used, when speech recognition was one of them.
  Map<String, dynamic> toSaved() =>
      {'stt': source, 'stt_url': url, 'stt_model': model, 'stt_api_key': apiKey};

  /// Read saved settings (fields that are missing or wrong keep their defaults).
  void applySaved(Map<String, dynamic> j) {
    String pick(String k, String fallback) => j[k] is String ? j[k] as String : fallback;
    source = speechSources.contains(j['stt']) ? j['stt'] as String : source;
    url = pick('stt_url', url);
    model = pick('stt_model', model);
    apiKey = pick('stt_api_key', apiKey);
  }

  /// Apply the fields present in [j]; an error message and no change when one
  /// is wrong or the address is missing. Moving [url] to another server without
  /// a new key drops the saved key. Removing the key alone is always possible.
  String? patch(Map<String, dynamic> j) {
    final next = SpeechConfig()..applySaved(toSaved());
    for (final MapEntry(key: k, value: v) in j.entries) {
      String? bad;
      switch (k) {
        case 'source':
          v is String && speechSources.contains(v) ? next.source = v : bad = speechSources.join(', ');
        case 'url':
          v is String && isHttpUrlOrEmpty(v) ? next.url = v.trim() : bad = 'an http(s) URL';
        case 'model':
          v is String ? next.model = v.trim() : bad = 'a string';
        case 'api_key':
          v is String ? next.apiKey = v.trim() : bad = 'a string';
        case 'api_key_set' || 'api_key_hint':
          break; // what GET shows; ignored
        default:
          return 'unknown field $k';
      }
      if (bad != null) return '$k must be $bad';
    }
    if (!j.containsKey('api_key') && originOf(next.url) != originOf(url)) next.apiKey = '';
    final removesKey = j.length == 1 && j['api_key'] == '';
    if (!removesKey && next.problem != null) return next.problem;
    applySaved(next.toSaved());
    return null;
  }
}

class SpeechInput {
  SpeechInput({required this.log, DateTime Function()? now}) : _now = now ?? DateTime.now;

  final void Function(String) log;
  final DateTime Function() _now;
  final config = SpeechConfig();

  /// Saves the settings (they are kept in one place with the LLM's).
  Future<void> Function()? save;

  /// A recording could not be turned into text.
  void Function(String error)? onFailed;

  /// The phone's recognition language (`voice.stt_locale` in `/phone/config`),
  /// e.g. ja_JP; empty until it is known.
  String locale = '';

  /// The language part of [locale] (ja), as the transcription API wants it.
  String get language => locale.split(RegExp('[-_]')).first.toLowerCase();

  final _changes = StreamController<void>.broadcast();

  /// The settings changed (smabo-app follows [SpeechConfig.source] with the mic).
  Stream<void> get changes => _changes.stream;

  /// How long an extension may take to turn a recording into text.
  static const answerWithin = Duration(seconds: 60);

  /// Recordings sent to the extension(s) and not answered yet: id → when.
  final Map<String, DateTime> _asked = {};
  // ids of an earlier run are not taken for this one's
  final String _run = Random().nextInt(1 << 32).toRadixString(16);
  int _lastId = 0;

  /// An id for one utterance, not used before.
  String newId() => 'stt-$_run-${++_lastId}';

  /// The id for a recording going to the extension(s) when its text is waited
  /// for; null when it is only sent out.
  String? askExtension() {
    if (config.source != 'extension') return null;
    final id = newId();
    _asked[id] = _now();
    return id;
  }

  /// Whether [id] is a recording still waiting for its text. Each is answered
  /// once: what comes late, again, or without having been asked for does not
  /// reach the conversation host.
  bool takeAnswer(String id) {
    final now = _now();
    _asked.removeWhere((_, t) => now.difference(t) > answerWithin);
    if (_asked.remove(id) != null) return true;
    log('stt: ignored text from an extension (no recording is waiting for "$id")');
    return false;
  }

  /// An extension could not recognise the recording.
  void failed(String error) {
    log('stt: $error');
    onFailed?.call(error);
  }

  /// The text heard in a recording ([base64Wav], as in `/speech/audio`), from
  /// the transcription API; null when nothing was heard or it failed.
  Future<String?> transcribe(String base64Wav) async {
    final problem = config.problem;
    if (problem != null) {
      failed(problem);
      return null;
    }
    try {
      final text = await Transcriber(
              url: config.url, model: config.model, apiKey: config.apiKey, language: language, timeout: answerWithin)
          .transcribe(base64Decode(base64Wav));
      log(text.isEmpty ? 'stt: heard nothing' : 'stt: heard "$text"');
      return text.isEmpty ? null : text;
    } on FormatException {
      failed('the recording is not base64');
    } on LlmError catch (e) {
      failed(e.message);
    }
    return null;
  }

  /// Change some settings and save them; an error message and no change when
  /// they cannot be used ([SpeechConfig.patch]).
  Future<String?> change(Map<String, dynamic> patch) async {
    final err = config.patch(patch);
    if (err != null) return err;
    if (config.source != 'extension') _asked.clear();
    await save?.call();
    log('stt: settings changed (${[for (final k in patch.keys) k == 'api_key' ? '$k (hidden)' : k].join(', ')})');
    if (!_changes.isClosed) _changes.add(null);
    return null;
  }

  void close() => _changes.close();

  /// Handle [req] when it is for `/speech/config`; false otherwise.
  Future<bool> handle(HttpRequest req) => settingsApi(req, '/speech/config', config.toJson, change);
}
