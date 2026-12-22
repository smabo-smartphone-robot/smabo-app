// Which web pages may talk to the server (origin.dart).
import 'dart:convert';
import 'dart:io';

import 'package:smabo_server/smabo_server.dart';
import 'package:test/test.dart';

import 'helpers.dart';

void main() {
  test('local addresses and names', () {
    for (final h in ['127.0.0.1', '10.1.2.3', '172.20.0.1', '192.168.1.5', '169.254.1.1', '100.100.1.1',
        '::1', '[fe80::1]', 'fd00::1', 'localhost', 'smabo-app.local', 'mypc', 'pc.lan', 'A.Home.Arpa']) {
      expect(isLocalHost(h), isTrue, reason: h);
    }
    for (final h in ['', '8.8.8.8', '172.32.0.1', '100.128.0.1', '2001:db8::1', 'evil.example', 'evil.example.',
        'local.evil.example', '10.0.0.1.evil.example', 'notlocal.com']) {
      expect(isLocalHost(h), isFalse, reason: h);
    }
  });

  test('who is let in', () {
    const ok = [
      ('192.168.1.5:9090', null),
      (null, null),
      ('smabo-app.local:9090', 'http://smabo-app.local:9090'),
      ('192.168.1.5:9090', 'http://localhost:5173'),
      ('192.168.1.5:9090', 'http://192.168.1.9:8080'),
      ('203.0.113.7:9090', 'http://203.0.113.7:9090'), // the server on a public address: its own page
    ];
    const no = [
      ('192.168.1.5:9090', 'http://evil.example'),
      ('192.168.1.5:9090', 'https://evil.example:9090'),
      ('192.168.1.5:9090', 'null'),
      ('192.168.1.5:9090', 'file://'),
      ('192.168.1.5:9090', 'http://8.8.8.8'),
      ('evil.example:9090', 'http://evil.example:9090'), // DNS rebinding
      ('evil.example:9090', null), // and its same-origin GET, which has no Origin
    ];
    for (final (host, origin) in ok) {
      expect(originAllowed(host: host, origin: origin), isTrue, reason: '$host $origin');
    }
    for (final (host, origin) in no) {
      expect(originAllowed(host: host, origin: origin), isFalse, reason: '$host $origin');
    }
  });

  test('only the files of the web folder are served', () async {
    final dir = await Directory.systemTemp.createTemp('smabo_web');
    addTearDown(() => dir.delete(recursive: true));
    for (final (name, text) in [('web/index.html', 'index'), ('web/a/b.txt', 'b'), ('secret.txt', 'SECRET'), ('web-other/x.txt', 'SECRET')]) {
      await (await File('${dir.path}/$name').create(recursive: true)).writeAsString(text);
    }
    final server = await startServer(web: WebFiles.dir('${dir.path}/web'));
    addTearDown(server.stop);
    Future<String> get(String path) async {
      final s = await Socket.connect('127.0.0.1', server.port); // as sent: HttpClient tidies the path
      s.write('GET $path HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n');
      return utf8.decodeStream(s);
    }

    expect(await get('/a/b.txt'), endsWith('b'));
    for (final p in ['/%2e%2e%2fsecret.txt', '/..%2fsecret.txt', '/a%2f..%2f..%2fsecret.txt', '/..%2fweb-other%2fx.txt', '/../secret.txt']) {
      expect(await get(p), isNot(contains('SECRET')), reason: p);
    }
  });

  group('the server', () {
    late Server server;
    setUp(() async => server = await startServer());
    tearDown(() async => server.stop());

    Future<HttpClientResponse> ask(String method, String path, {String? origin, String? host, Object? body}) async {
      final client = HttpClient();
      addTearDown(() => client.close(force: true));
      final req = await client.openUrl(method, Uri.parse('http://127.0.0.1:${server.port}$path'));
      if (origin != null) req.headers.set('origin', origin);
      if (host != null) req.headers.set('host', host);
      if (body != null) req.write(jsonEncode(body));
      return req.close();
    }

    test('another site cannot open the WebSocket', () async {
      await expectLater(
          WebSocket.connect('ws://127.0.0.1:${server.port}/web', headers: {'origin': 'http://evil.example'}),
          throwsA(isA<WebSocketException>()));
      final ws = await WebSocket.connect('ws://127.0.0.1:${server.port}/web', headers: {'origin': 'http://localhost:5173'});
      await ws.close();
    });

    test('another site cannot read or change settings', () async {
      const evil = 'http://evil.example';
      for (final (method, path) in [
        ('GET', '/llm/config'), ('POST', '/tools/config'), ('GET', '/speech/config'), ('POST', '/mcp'),
        ('GET', '/devices/smabo-mcu/config'), ('OPTIONS', '/llm/config'), //
      ]) {
        final r = await ask(method, path, origin: evil, body: method == 'POST' ? {'allow_motion': false} : null);
        expect((r.statusCode, r.headers.value('access-control-allow-origin')), (403, null), reason: '$method $path');
        final rebound = await ask(method, path, host: 'evil.example:${server.port}');
        expect(rebound.statusCode, 403, reason: '$method $path rebound');
      }
      expect((await ask('GET', '/tools/config')).statusCode, 200);
    });

    test('a page on the local network can, and is told so (CORS)', () async {
      for (final method in ['GET', 'OPTIONS']) {
        final r = await ask(method, '/llm/config', origin: 'http://localhost:5173');
        expect(r.statusCode, method == 'GET' ? 200 : 204);
        expect(r.headers.value('access-control-allow-origin'), 'http://localhost:5173');
        expect(r.headers.value('vary'), contains('Origin'));
      }
    });
  });
}
