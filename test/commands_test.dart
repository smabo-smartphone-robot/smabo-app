import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:smabo/core/wire/commands.dart';

void main() {
  group('CommandGoal.parse', () {
    test('reads the id and the arguments', () {
      final g = CommandGoal.parse({'data': '{"id":"r1","text":"hi"}'})!;
      expect(g.id, 'r1');
      expect(g.text('text'), 'hi');
      expect(g.text('name'), '');
    });

    test('is null without an id or JSON', () {
      expect(CommandGoal.parse({'data': '{"text":"hi"}'}), isNull);
      expect(CommandGoal.parse({'data': '{"id":""}'}), isNull);
      expect(CommandGoal.parse({'data': 'hi'}), isNull);
      expect(CommandGoal.parse({'data': '[1]'}), isNull);
      expect(CommandGoal.parse({}), isNull);
    });
  });

  test('commandResult', () {
    expect(jsonDecode(commandResult('r1', 'succeeded')['data'] as String),
        {'id': 'r1', 'status': 'succeeded'});
    expect(jsonDecode(commandResult('r1', 'rejected', 'tts_off')['data'] as String),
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
}
