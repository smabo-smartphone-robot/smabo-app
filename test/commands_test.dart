import 'package:flutter_test/flutter_test.dart';
import 'package:smabo/core/wire/commands.dart';

void main() {
  group('CommandGoal.parse', () {
    test('reads the id and the arguments', () {
      final g = CommandGoal.parse({'id': 'r1', 'text': 'hi'})!;
      expect(g.id, 'r1');
      expect(g.text('text'), 'hi');
      expect(g.text('name'), '');
    });

    test('is null without an id', () {
      expect(CommandGoal.parse({'text': 'hi'}), isNull);
      expect(CommandGoal.parse({'id': ''}), isNull);
      expect(CommandGoal.parse({}), isNull);
    });
  });

  test('commandResult', () {
    expect(commandResult('r1', 'succeeded'),
        {'id': 'r1', 'status': 'succeeded'});
    expect(commandResult('r1', 'rejected', 'tts_off'),
        {'id': 'r1', 'status': 'rejected', 'reason': 'tts_off'});
  });

  group('sayRejection', () {
    String? r(String text, {bool tts = true, bool ignore = false, String last = ''}) =>
        sayRejection(text, ttsEnabled: tts, ignoreRepeated: ignore, lastText: last);

    test('reads aloud by default', () => expect(r('hi'), isNull));
    test('empty text', () => expect(r('  '), CommandReason.empty));
    test('TTS off', () => expect(r('hi', tts: false), CommandReason.ttsOff));
    test('repeated only when ignoring repeats', () {
      expect(r('hi', last: 'hi'), isNull);
      expect(r('hi', ignore: true, last: 'hi'), CommandReason.repeated);
      expect(r('hi', ignore: true, last: 'yo'), isNull);
    });
    test('empty before repeated before TTS off', () {
      expect(r('', tts: false, ignore: true, last: ''), CommandReason.empty);
      expect(r('hi', tts: false, ignore: true, last: 'hi'), CommandReason.repeated);
    });
  });

  test('the phone tells its camera, and takes only the photos asked of it', () {
    final cams = phoneCameras(60)['cameras'] as List;
    expect(cams.single['name'], 'phone');
    expect(cams.single['parent'], 'base_link');
    expect(cams.single['hfov'], closeTo(1.0472, 1e-4));
    expect(asksPhoneCamera({'id': '1'}), true);
    expect(asksPhoneCamera({'id': '1', 'camera': ''}), true);
    expect(asksPhoneCamera({'id': '1', 'camera': 'phone'}), true);
    expect(asksPhoneCamera({'id': '1', 'camera': 'hand'}), false);
  });
}
