import 'dart:ui' show PlatformDispatcher;

import 'ja.dart';

/// UI language: the English text is the key, [ja] translates it, and a text
/// missing from [ja] stays English.
///
/// Setting values: 'auto' (follow the phone), 'en', 'ja'.
class I18n {
  I18n._();

  static const settings = ['auto', 'en', 'ja'];
  static String _lang = 'en';

  /// The language in use now: 'en' or 'ja'.
  static String get lang => _lang;

  /// Apply a setting value. [system] is the phone's language code (for tests).
  static void apply(String setting, {String? system}) {
    final sys = system ?? PlatformDispatcher.instance.locale.languageCode;
    _lang = switch (setting) {
      'en' => 'en',
      'ja' => 'ja',
      _ => sys == 'ja' ? 'ja' : 'en',
    };
  }
}

/// [en] in the current language. `{name}` in the text is replaced from [args].
String tr(String en, [Map<String, Object?> args = const {}]) {
  var s = I18n.lang == 'ja' ? (ja[en] ?? en) : en;
  args.forEach((k, v) => s = s.replaceAll('{$k}', '$v'));
  return s;
}
