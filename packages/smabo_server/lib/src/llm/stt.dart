/// Speech to text outside the phone, for the conversation host: the recorded
/// utterance (a WAV) goes to a transcription API shaped like OpenAI's
/// (`POST {url}/audio/transcriptions`, multipart: file, model, language,
/// response_format=json → `{"text"}`). The same shape is served by OpenAI's
/// cloud and by speech-to-text servers one can run on a PC.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'llm_client.dart' show LlmError;

class Transcriber {
  Transcriber({required this.url, this.model = '', this.apiKey = '', this.language = '', this.timeout = const Duration(seconds: 30)});

  /// e.g. https://api.openai.com/v1 (`/audio/transcriptions` is added).
  final String url;

  /// Empty: not sent (servers with one model ignore it anyway).
  final String model;
  final String apiKey;

  /// ISO-639-1 (ja, en): helps the recogniser; empty to let it guess.
  final String language;
  final Duration timeout;

  /// The text heard in [wav]; [LlmError] when the API fails.
  Future<String> transcribe(List<int> wav) async {
    final base = url.endsWith('/') ? url.substring(0, url.length - 1) : url;
    final Uri uri;
    try {
      uri = Uri.parse('$base/audio/transcriptions');
      if (!uri.hasScheme) throw const FormatException();
    } on FormatException {
      throw LlmError('the speech-to-text address is not a URL');
    }
    final boundary = 'smabo-${Random().nextInt(1 << 32).toRadixString(16)}${DateTime.now().microsecondsSinceEpoch}';
    final body = BytesBuilder(copy: false);
    void field(String name, String value) {
      body.add(utf8.encode('--$boundary\r\nContent-Disposition: form-data; name="$name"\r\n\r\n$value\r\n'));
    }

    if (model.isNotEmpty) field('model', model);
    if (language.isNotEmpty) field('language', language);
    field('response_format', 'json');
    body.add(utf8.encode('--$boundary\r\nContent-Disposition: form-data; name="file"; filename="speech.wav"\r\n'
        'Content-Type: audio/wav\r\n\r\n'));
    body.add(wav);
    body.add(utf8.encode('\r\n--$boundary--\r\n'));

    final http = HttpClient();
    try {
      final req = await http.postUrl(uri).timeout(timeout);
      req.headers.set(HttpHeaders.contentTypeHeader, 'multipart/form-data; boundary=$boundary');
      if (apiKey.isNotEmpty) req.headers.set(HttpHeaders.authorizationHeader, 'Bearer $apiKey');
      req.add(body.takeBytes());
      final res = await req.close().timeout(timeout);
      final text = await utf8.decodeStream(res).timeout(timeout);
      if (res.statusCode != 200) {
        throw LlmError('speech-to-text HTTP ${res.statusCode}: ${text.length > 300 ? '${text.substring(0, 300)}…' : text}');
      }
      final j = jsonDecode(text);
      if (j is! Map || j['text'] is! String) throw LlmError('no text in the speech-to-text answer');
      return (j['text'] as String).trim();
    } on TimeoutException {
      throw LlmError('no speech-to-text answer in ${timeout.inSeconds} s');
    } on SocketException catch (e) {
      throw LlmError('cannot connect to speech-to-text: ${e.message}');
    } on HttpException catch (e) {
      throw LlmError(e.message);
    } on FormatException {
      throw LlmError('the speech-to-text answer is not JSON');
    } finally {
      http.close(force: true);
    }
  }
}
