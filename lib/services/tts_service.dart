import 'package:flutter_tts/flutter_tts.dart';

/// Text-to-speech wrapper used to read aloud `std_msgs/String` messages
/// received on `/speech/say`.
class TtsService {
  final FlutterTts _tts = FlutterTts();
  bool _ready = false;

  Future<void> init(String language) async {
    await _tts.setLanguage(language);
    await _tts.setSpeechRate(0.5);
    await _tts.setVolume(1.0);
    await _tts.setPitch(1.0);
    // speak() then returns when the utterance ends (for /speech/say/result)
    await _tts.awaitSpeakCompletion(true);
    _ready = true;
  }

  Future<void> setLanguage(String language) async {
    await _tts.setLanguage(language);
  }

  /// Speak [text]. Interrupts any current utterance. Completes when it has
  /// been read to the end (true), or could not be read or was stopped (false;
  /// Android reports a stop, iOS leaves a stopped utterance's future open).
  Future<bool> speak(String text) async {
    if (!_ready || text.trim().isEmpty) return false;
    await _tts.stop();
    final r = await _tts.speak(text);
    return r == 1;
  }

  Future<void> stop() => _tts.stop();
}
