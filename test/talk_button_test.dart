// The face screen's talk button (listening no longer starts by tapping the face).

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:smabo/ui/face/face_screen.dart';

void main() {
  testWidgets('starts listening when pressed, and not again while listening', (tester) async {
    var pressed = 0;
    Widget at(bool listening) => MaterialApp(
        home: Scaffold(body: TalkButton(listening: listening, onPressed: () => pressed++)));
    await tester.pumpWidget(at(false));
    await tester.tap(find.byType(TalkButton));
    expect(pressed, 1);
    await tester.pumpWidget(at(true));
    await tester.tap(find.byType(TalkButton));
    expect(pressed, 1);
  });
}
