import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:smabo/core/models/app_settings.dart';

void main() {
  test('the app always connects to its own hub', () {
    final s = AppSettings();
    expect(s.serverUrl, 'ws://127.0.0.1:9090');
  });

  test('what is sent outside: text and results by default, saved', () async {
    SharedPreferences.setMockInitialValues({});
    final d = AppSettings();
    expect((d.sendText, d.sendAudio, d.sendResults, d.sendVideo), (true, false, true, false));
    final s = AppSettings()
      ..sendAudio = true
      ..sendVideo = true;
    await s.save();
    final l = await AppSettings.load();
    expect((l.sendText, l.sendAudio, l.sendResults, l.sendVideo), (true, true, true, true));
  });

  test('the earlier either-or speech setting carries over', () async {
    SharedPreferences.setMockInitialValues({'flutter.smabo.speechToExtension': true});
    final l = await AppSettings.load();
    expect((l.sendText, l.sendAudio), (false, true));
  });
}
