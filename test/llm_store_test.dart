import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:smabo/services/server_service.dart';

class FakeSecrets implements SecretStore {
  final data = <String, String>{};
  bool broken = false;
  @override
  Future<String?> read(String key) async => broken ? throw StateError('broken') : data[key];
  @override
  Future<void> write(String key, String value) async {
    if (broken) throw StateError('broken');
    value.isEmpty ? data.remove(key) : data[key] = value;
  }
}

void main() {
  const k = PrefsLlmConfigStore.key;
  Future<String> prefs() async => (await SharedPreferences.getInstance()).getString(k) ?? '';

  test('keys go to the secure storage, never to the preferences', () async {
    SharedPreferences.setMockInitialValues({});
    final secrets = FakeSecrets();
    await PrefsLlmConfigStore(secrets: secrets).save({'model': 'm', 'api_key': 'TESTKEY1', 'stt_api_key': ''});
    expect(await prefs(), isNot(contains('TESTKEY1')));
    expect(secrets.data, {'$k.api_key': 'TESTKEY1'});
    final j = (await PrefsLlmConfigStore(secrets: secrets).load())!;
    expect((j['model'], j['api_key'], j['stt_api_key']), ('m', 'TESTKEY1', ''));
    await PrefsLlmConfigStore(secrets: secrets).save({...j, 'api_key': ''});
    expect(secrets.data, isEmpty); // removing a key removes it
  });

  test('a key an earlier version saved is moved over', () async {
    SharedPreferences.setMockInitialValues({k: jsonEncode({'model': 'm', 'api_key': 'TESTKEY2'})});
    final secrets = FakeSecrets();
    final j = (await PrefsLlmConfigStore(secrets: secrets).load())!;
    expect(j['api_key'], 'TESTKEY2');
    expect(secrets.data['$k.api_key'], 'TESTKEY2');
    expect(await prefs(), isNot(contains('TESTKEY2')));
    expect(await prefs(), contains('"m"'));
  });

  test('a failing secure storage loses nothing', () async {
    SharedPreferences.setMockInitialValues({k: jsonEncode({'model': 'm', 'api_key': 'TESTKEY3'})});
    final secrets = FakeSecrets()..broken = true;
    expect((await PrefsLlmConfigStore(secrets: secrets).load())!['api_key'], 'TESTKEY3');
    expect(await prefs(), contains('TESTKEY3')); // moved next time

    SharedPreferences.setMockInitialValues({k: jsonEncode({'model': 'm'})});
    secrets
      ..broken = false
      ..data['$k.api_key'] = 'TESTKEY4'
      ..broken = true;
    final store = PrefsLlmConfigStore(secrets: secrets);
    expect((await store.load())!['api_key'], isNull);
    secrets.broken = false;
    await store.save({'model': 'n', 'api_key': '', 'stt_api_key': ''});
    expect(secrets.data['$k.api_key'], 'TESTKEY4'); // unread, so not erased by the empty one
  });
}
