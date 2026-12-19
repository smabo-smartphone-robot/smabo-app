import 'package:flutter_test/flutter_test.dart';
import 'package:smabo/services/speech_service.dart';

void main() {
  (bool, bool) route(String source, {bool ext = false, bool audio = false, bool can = true}) {
    final r = speechRoute(source: source, extension: ext, sendAudio: audio, canRecognizeRecording: can);
    return (r.record, r.recognize);
  }

  test('the phone recognises speech when it is the source', () {
    expect(route('phone'), (false, true));
    expect(route('phone', ext: true), (false, true));
    expect(route('phone', audio: true), (false, true)); // nobody to send it to
  });

  test('sending the audio too never loses the text', () {
    expect(route('phone', ext: true, audio: true), (true, true));
    expect(route('phone', ext: true, audio: true, can: false), (false, true));
  });

  test('an outside service or an extension gets the recording; the phone does not recognise it too', () {
    for (final audio in [false, true]) {
      expect(route('api', ext: true, audio: audio), (true, false));
      expect(route('extension', ext: true, audio: audio), (true, false));
    }
    expect(route('api'), (true, false));
  });

  test('with no extension connected the phone recognises it', () => expect(route('extension'), (false, true)));
}
