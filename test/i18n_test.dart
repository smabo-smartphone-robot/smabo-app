import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:smabo/core/i18n/i18n.dart';
import 'package:smabo/core/i18n/ja.dart';

/// The English keys written in lib/: tr('...') (adjacent literals joined)
/// and the labels the UI helpers translate themselves.
Set<String> keysInLib() {
  const lit = r"'((?:[^'\\]|\\.)*)'";
  final trCall = RegExp(r"\btr\(\s*((?:" + lit + r"\s*)+)");
  final helper = RegExp(r"\b(_section|_sectionHeader|_intField|_textField|_colorRow|_sizeRow|_hostPort|_Hint|_tile|_eyeEditor)\(\s*(?:'[LR]',\s*)?" + lit);
  final one = RegExp(lit);
  String unescape(String s) => s.replaceAllMapped(RegExp(r'\\(.)'), (m) => m[1]!);
  final out = <String>{};
  for (final f in Directory('lib').listSync(recursive: true)) {
    if (f is! File || !f.path.endsWith('.dart') || f.path.endsWith('ja.dart')) continue;
    final s = f.readAsStringSync();
    for (final m in trCall.allMatches(s)) {
      out.add(one.allMatches(m[1]!).map((x) => unescape(x[1]!)).join());
    }
    if (f.path.contains('/ui/')) {
      for (final m in helper.allMatches(s)) {
        out.add(unescape(m[2]!));
      }
    }
  }
  return out;
}

void main() {
  test('every UI text has a Japanese entry', () {
    final missing = keysInLib().where((k) => !ja.containsKey(k)).toList();
    expect(missing, isEmpty);
  });

  test('placeholders match', () {
    final ph = RegExp(r'\{(\w+)\}');
    for (final e in ja.entries) {
      final a = ph.allMatches(e.key).map((m) => m[1]).toSet();
      final b = ph.allMatches(e.value).map((m) => m[1]).toSet();
      expect(b, a, reason: e.key);
    }
  });

  test('auto follows the phone; English is the fallback', () {
    I18n.apply('auto', system: 'ja');
    expect(tr('Settings'), '設定');
    expect(tr('Say "{word}"', {'word': 'smabo'}), '「smabo」と話しかけてください');
    expect(tr('not in the table'), 'not in the table');
    I18n.apply('auto', system: 'fr');
    expect(tr('Settings'), 'Settings');
    I18n.apply('ja', system: 'en');
    expect(I18n.lang, 'ja');
    I18n.apply('en', system: 'ja');
    expect(tr('Settings'), 'Settings');
  });
}
