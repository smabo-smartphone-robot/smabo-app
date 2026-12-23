import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:smabo_server/smabo_server.dart';
import 'package:test/test.dart';

import 'helpers.dart';

Map<String, dynamic> data(Map<String, dynamic> frame) =>
    (frame['msg'] as Map).cast<String, dynamic>();

Map<String, dynamic> tool(String name, {Map<String, dynamic>? meta, Map<String, dynamic>? props}) => {
      'name': name,
      'description': 'test tool $name',
      'input_schema': jsonEncode({'type': 'object', 'properties': props ?? {}}),
      if (meta?['smabo/moves'] case final bool moves) 'moves': moves,
      if (meta?['smabo/timeout_s'] case final num s) 'timeout_s': s,
    };

Map<String, dynamic> toolsFrame(List<Object> defs) => pub('/tools/list', {'tools': defs});

/// The first frame on [topic] (waits up to 2 s).
Future<Map<String, dynamic>> waitFor(TestWs c, String topic) async {
  for (var i = 0; i < 100; i++) {
    final i0 = c.inbox.indexWhere((f) => f['topic'] == topic);
    if (i0 >= 0) return c.inbox.removeAt(i0);
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
  throw StateError('no $topic');
}

/// A fake LLM: answers each request with the next of [replies] and keeps what was asked.
class FakeLlm {
  FakeLlm(this.replies);
  final List<Map<String, dynamic>> replies;
  final requests = <(Map<String, String>, Map<String, dynamic>)>[];
  late HttpServer server;
  int get port => server.port;

  Future<void> start() async {
    server = await HttpServer.bind('127.0.0.1', 0);
    server.listen((req) async {
      final body = (jsonDecode(await utf8.decodeStream(req)) as Map).cast<String, dynamic>();
      final headers = <String, String>{};
      req.headers.forEach((k, v) => headers[k] = v.join(','));
      requests.add((headers, body));
      final reply = replies.isEmpty ? <String, dynamic>{} : replies.removeAt(0);
      req.response.statusCode = reply['_status'] as int? ?? 200;
      req.response.headers.contentType = ContentType.json;
      req.response.write(jsonEncode(reply..remove('_status')));
      await req.response.close();
    });
  }

  Future<void> close() => server.close(force: true);
}

Map<String, dynamic> openAiText(String text) => {
      'choices': [
        {
          'message': {'role': 'assistant', 'content': text}
        }
      ]
    };

Map<String, dynamic> openAiCall(String name, Map<String, dynamic> args, {String text = ''}) => {
      'choices': [
        {
          'message': {
            'role': 'assistant',
            'content': text.isEmpty ? null : text,
            'tool_calls': [
              {
                'id': 'call_1',
                'type': 'function',
                'function': {'name': name, 'arguments': jsonEncode(args)}
              }
            ]
          }
        }
      ]
    };

/// The app side of a command: answer [topic]'s goal with accepted then [status].
Future<Map<String, dynamic>> answerGoal(TestWs app, String topic, String resultTopic, {String status = 'succeeded'}) async {
  final goal = data(await waitFor(app, topic));
  app.send(pub(resultTopic, {'id': goal['id'], 'status': 'accepted'}));
  app.send(pub(resultTopic, {'id': goal['id'], 'status': status}));
  return goal;
}

Future<(int, Map<String, dynamic>)> http(String method, int port, String path,
    {Object? body, Map<String, String> headers = const {}}) async {
  final c = HttpClient();
  try {
    final req = await c.openUrl(method, Uri.parse('http://127.0.0.1:$port$path'));
    headers.forEach(req.headers.set);
    if (body != null) {
      req.headers.contentType = ContentType.json;
      req.write(jsonEncode(body));
    }
    final res = await req.close();
    final text = await utf8.decodeStream(res);
    return (res.statusCode, text.isEmpty ? <String, dynamic>{} : (jsonDecode(text) as Map).cast<String, dynamic>());
  } finally {
    c.close(force: true);
  }
}

void main() {
  group('schemaError', () {
    final schema = {
      'type': 'object',
      'properties': {
        'x': {'type': 'number', 'minimum': 0, 'maximum': 2},
        'mode': {'type': 'string', 'enum': ['a', 'b']},
        'n': {'type': 'integer'},
      },
      'required': ['x'],
    };
    test('accepts what fits', () {
      expect(schemaError({'x': 1, 'mode': 'a', 'n': 3}, schema), isNull);
      expect(schemaError({'x': 2.0, 'n': 3.0}, schema), isNull);
    });
    test('says what does not fit', () {
      expect(schemaError({}, schema), contains('args.x is required'));
      expect(schemaError({'x': 3}, schema), contains('at most 2'));
      expect(schemaError({'x': 1, 'mode': 'c'}, schema), contains('one of a, b'));
      expect(schemaError({'x': '1'}, schema), contains('must be number'));
      expect(schemaError({'x': 1, 'n': 1.5}, schema), contains('must be integer'));
      expect(schemaError([], schema), contains('must be object'));
    });
  });

  group('tool layer', () {
    late Server server;
    setUp(() async => server = await startServer());
    tearDown(() => server.stop());

    test('smabo\'s own tools are listed; get_status reads the server', () async {
      final names = [for (final t in await server.llm.tools.list()) t.name];
      expect(names, ['say', 'set_expression', 'get_status']);
      final r = await server.llm.tools.call('get_status', {}, caller: 'test');
      expect(r.ok, isTrue);
      final s = jsonDecode(r.content!) as Map;
      expect(s['connected'], isEmpty);
      expect(s['robot_connected'], isFalse);
      expect(s['driven_from_browser'], isFalse);
    });

    test('say goes to the app with an id and waits for the end', () async {
      final a = await app(server);
      await a.drain();
      final call = server.llm.tools.call('say', {'text': 'こんにちは'}, caller: 'test');
      final goal = await answerGoal(a, '/speech/say', '/speech/say/result');
      expect(goal['text'], 'こんにちは');
      expect(goal['id'], startsWith('server-'));
      expect((await call).status, 'succeeded');
    });

    test('a rejected expression comes back with its reason', () async {
      final a = await app(server);
      await a.drain();
      final call = server.llm.tools.call('set_expression', {'name': 'nope'}, caller: 'test');
      final goal = data(await waitFor(a, '/robot_face/expression'));
      a.send(pub('/robot_face/expression/result', {'id': goal['id'], 'status': 'rejected', 'reason': 'unknown_name'}));
      final r = await call;
      expect(r.status, 'rejected');
      expect(r.text, 'rejected: unknown_name');
    });

    test('without the app, say is rejected', () async {
      final r = await server.llm.tools.call('say', {'text': 'hi'}, caller: 'test');
      expect(r.reason, ToolReason.nobodyThere);
    });

    test('wrong arguments and unknown tools are rejected', () async {
      expect((await server.llm.tools.call('say', {}, caller: 'test')).reason, startsWith(ToolReason.invalidArgs));
      expect((await server.llm.tools.call('fly', {}, caller: 'test')).reason, ToolReason.unknownTool);
    });

    test('an extension registers tools, gets called and answers', () async {
      final e = await ext(server);
      e.send(toolsFrame([
        tool('greet', meta: {'smabo/moves': false}, props: {'who': {'type': 'string'}}),
        tool('go_to', meta: {'smabo/moves': true}),
        tool('spin'), // says nothing: taken as moving
        tool('say', meta: {'smabo/moves': false}),
        {'name': 'bad name!', 'description': 'x'},
      ]));
      final status = data(await waitFor(e, '/tools/status'));
      expect(status['accepted'], ['greet', 'go_to', 'spin']);
      expect([for (final r in status['rejected'] as List) r['name']], ['say', 'bad name!']);
      expect((status['rejected'] as List).first['reason'], 'duplicate');

      final names = [for (final t in await server.llm.tools.list()) t.name];
      expect(names, ['say', 'set_expression', 'get_status', 'greet']); // moving tools not offered
      expect((await server.llm.tools.call('go_to', {}, caller: 'test')).reason, ToolReason.movesNotAllowed);
      expect((await server.llm.tools.call('spin', {}, caller: 'test')).reason, ToolReason.movesNotAllowed);

      final call = server.llm.tools.call('greet', {'who': 'Aoi'}, caller: 'test');
      final c = data(await waitFor(e, '/tools/call'));
      expect(c['name'], 'greet');
      expect(jsonDecode(c['args'] as String), {'who': 'Aoi'});
      e.send(pub('/tools/result', {'id': c['id'], 'status': 'succeeded', 'content': 'said hello to Aoi'}));
      final r = await call;
      expect(r.ok, isTrue);
      expect(r.text, 'said hello to Aoi');
      await e.close();
    });

    test('another extension cannot take a registered name or answer its calls', () async {
      final e1 = await ext(server);
      final e2 = await ext(server);
      e1.send(toolsFrame([tool('greet', meta: {'smabo/moves': false})]));
      await waitFor(e1, '/tools/status');
      e2.send(toolsFrame([tool('greet', meta: {'smabo/moves': false})]));
      expect((data(await waitFor(e2, '/tools/status'))['rejected'] as List).first['reason'], 'duplicate');
      final call = server.llm.tools.call('greet', {}, caller: 'test');
      final c = data(await waitFor(e1, '/tools/call'));
      e2.send(pub('/tools/result', {'id': c['id'], 'status': 'aborted'}));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      e1.send(pub('/tools/result', {'id': c['id'], 'status': 'succeeded'}));
      expect((await call).ok, isTrue);
      await e1.close();
      await e2.close();
    });

    test('a new /tools/list replaces the extension\'s list', () async {
      final e = await ext(server);
      e.send(toolsFrame([tool('a', meta: {'smabo/moves': false})]));
      await waitFor(e, '/tools/status');
      e.send(toolsFrame([tool('b', meta: {'smabo/moves': false})]));
      await waitFor(e, '/tools/status');
      expect([for (final t in await server.llm.tools.list()) t.name], ['say', 'set_expression', 'get_status', 'b']);
      await e.close();
    });

    test('an id on /tools/list comes back in /tools/status', () async {
      final e = await ext(server);
      Future<Map<String, dynamic>> send(Object d) async {
        e.send(pub('/tools/list', d));
        return data(await waitFor(e, '/tools/status'));
      }

      final greet = tool('greet', meta: {'smabo/moves': false});
      expect(await send({'id': 'a-1', 'tools': [greet]}), {'id': 'a-1', 'accepted': ['greet'], 'rejected': <Object>[]});
      expect((await send({'tools': <Object>[]})).keys, ['accepted', 'rejected']);
      expect(await send({'tools': [greet]}), {'accepted': ['greet'], 'rejected': <Object>[]});
      final bad = await send({'id': 'a-2', 'tools': 'greet'}); // not a list: nothing changes
      expect((bad['id'], (bad['rejected'] as List).length), ('a-2', 1));
      expect([for (final t in await server.llm.tools.list()) t.name], contains('greet'));
      await e.close();
    });

    test('when the extension leaves, its tools go and its calls are aborted', () async {
      final e = await ext(server);
      var changes = 0;
      server.llm.tools.onToolsChanged = () => changes++;
      e.send(toolsFrame([tool('wait', meta: {'smabo/moves': false})]));
      await waitFor(e, '/tools/status');
      final call = server.llm.tools.call('wait', {}, caller: 'test');
      await waitFor(e, '/tools/call');
      await e.close();
      final r = await call;
      expect(r.status, 'aborted');
      expect(r.reason, ToolReason.extensionDisconnected);
      expect([for (final t in await server.llm.tools.list()) t.name], isNot(contains('wait')));
      expect(changes, 2);
    });

    test('a call that gets no answer times out', () async {
      final e = await ext(server);
      e.send(toolsFrame([tool('slow', meta: {'smabo/moves': false, 'smabo/timeout_s': 0.2})]));
      await waitFor(e, '/tools/status');
      final r = await server.llm.tools.call('slow', {}, caller: 'test');
      expect(r.reason, ToolReason.timeout);
      await e.close();
    });
  });

  group('LLM clients', () {
    late FakeLlm llm;
    tearDown(() => llm.close());

    final history = [
      LlmMessage.user('台所に行って'),
      LlmMessage.assistant('行くね', [
        ToolCall('c1', 'go_to', {'place': 'kitchen'})
      ]),
      LlmMessage.tool('c1', 'go_to', 'arrived'),
    ];
    final tools = [
      ToolDef('go_to', 'move', {'type': 'object'}, {'smabo/moves': true})
    ];

    test('OpenAI-compatible: the request and a tool call in the answer', () async {
      llm = FakeLlm([openAiCall('set_expression', {'name': 'happy'}, text: '<think>hmm</think>着いたよ')]);
      await llm.start();
      final c = OpenAiCompatible(url: 'http://127.0.0.1:${llm.port}/v1/', model: 'm', apiKey: 'k');
      final r = await c.generate('sys', history, tools);
      c.close();
      expect(r.text, '着いたよ');
      expect(r.toolCalls.single.name, 'set_expression');
      expect(r.toolCalls.single.args, {'name': 'happy'});
      final (headers, body) = llm.requests.single;
      expect(headers['authorization'], 'Bearer k');
      expect(body['model'], 'm');
      final msgs = body['messages'] as List;
      expect(msgs[0], {'role': 'system', 'content': 'sys'});
      expect(msgs[2]['tool_calls'][0]['function'], {'name': 'go_to', 'arguments': '{"place":"kitchen"}'});
      expect(msgs[3], {'role': 'tool', 'tool_call_id': 'c1', 'content': 'arrived'});
      final t = (body['tools'] as List).single as Map;
      expect(t['function'], {'name': 'go_to', 'description': 'move', 'parameters': {'type': 'object'}});
      expect(jsonEncode(body), isNot(contains('_meta')));
      expect(jsonEncode(body), isNot(contains('smabo/moves')));
    });

    test('Claude: the request and a tool call in the answer', () async {
      llm = FakeLlm([
        {
          'content': [
            {'type': 'text', 'text': 'うれしい'},
            {'type': 'tool_use', 'id': 'tu1', 'name': 'set_expression', 'input': {'name': 'happy'}},
          ],
          'stop_reason': 'tool_use',
        }
      ]);
      await llm.start();
      final c = ClaudeMessages(url: 'http://127.0.0.1:${llm.port}', model: 'm', apiKey: 'k');
      final r = await c.generate('sys', [...history, LlmMessage.tool('c2', 'x', 'bad', isError: true)], tools);
      c.close();
      expect(r.text, 'うれしい');
      expect(r.toolCalls.single.id, 'tu1');
      final (headers, body) = llm.requests.single;
      expect(headers['x-api-key'], 'k');
      expect(headers['anthropic-version'], ClaudeMessages.apiVersion);
      expect(body['system'], 'sys');
      final msgs = body['messages'] as List;
      expect([for (final m in msgs) m['role']], ['user', 'assistant', 'user']);
      expect(msgs[1]['content'][1], {'type': 'tool_use', 'id': 'c1', 'name': 'go_to', 'input': {'place': 'kitchen'}});
      expect(msgs[2]['content'], [
        {'type': 'tool_result', 'tool_use_id': 'c1', 'content': 'arrived'},
        {'type': 'tool_result', 'tool_use_id': 'c2', 'content': 'bad', 'is_error': true},
      ]);
      expect((body['tools'] as List).single, {'name': 'go_to', 'description': 'move', 'input_schema': {'type': 'object'}});
    });

    test('an HTTP error becomes an LlmError', () async {
      llm = FakeLlm([
        {'_status': 401, 'error': 'bad key'}
      ]);
      await llm.start();
      final c = OpenAiCompatible(url: 'http://127.0.0.1:${llm.port}/v1', model: 'm');
      await expectLater(c.generate('', [LlmMessage.user('hi')], []), throwsA(isA<LlmError>()));
      c.close();
    });

    test('nothing listening becomes an LlmError', () async {
      llm = FakeLlm([]);
      await llm.start();
      final port = llm.port;
      await llm.close();
      final c = OpenAiCompatible(url: 'http://127.0.0.1:$port/v1', model: 'm');
      await expectLater(c.generate('', [LlmMessage.user('hi')], []), throwsA(isA<LlmError>()));
      c.close();
    });
  });

  group('conversation host', () {
    late Server server;
    late FakeLlm llm;
    late TestWs a;
    setUp(() async {
      server = await startServer();
      a = await app(server);
      await a.drain();
    });
    tearDown(() async {
      await a.close();
      await llm.close();
      await server.stop();
    });

    Future<void> use(List<Map<String, dynamic>> replies, [Map<String, dynamic> more = const {}]) async {
      llm = FakeLlm(replies);
      await llm.start();
      expect(
          server.llm.config.patch({
            'enabled': true,
            'kind': 'openai',
            'url': 'http://127.0.0.1:${llm.port}/v1',
            'model': 'm',
            ...more,
          }),
          isNull);
    }

    void hear(String text) => a.send(pub('/speech_to_text', {'text': text}));

    test('what the phone heard is answered aloud; the LLM does not see say', () async {
      await use([
        openAiCall('set_expression', {'name': 'happy'}),
        openAiText('こんにちは！'),
      ]);
      hear('こんにちは');
      await answerGoal(a, '/robot_face/expression', '/robot_face/expression/result');
      final say = await answerGoal(a, '/speech/say', '/speech/say/result');
      expect(say['text'], 'こんにちは！');
      final offered = [for (final t in llm.requests.first.$2['tools'] as List) t['function']['name']];
      expect(offered, ['set_expression', 'get_status']);
      final second = llm.requests[1].$2['messages'] as List;
      expect(second.last['role'], 'tool');
      expect(second.last['content'], 'done');
      expect(server.llm.agent.history.length, 4);
    });

    test('off: nothing is asked', () async {
      await use([openAiText('x')], {'enabled': false});
      hear('こんにちは');
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(llm.requests, isEmpty);
    });

    test('speech is answered only from the chosen source', () async {
      await use([openAiText('はい')]);
      final e = await ext(server);
      await e.drain();
      e.send(pub('/speech_to_text', {'text': 'ねえ'})); // the phone is the source: not answered
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(llm.requests, isEmpty);
      server.speech.config.patch({'source': 'extension'});
      hear('こっちは聞かない');
      a.send(pub('/speech/audio', {'data': 'AAAA'}));
      final id = (await waitFor(e, '/speech/audio'))['msg']['id'];
      e.send(pub('/speech_to_text', {'text': 'ねえ', 'id': id}));
      expect((await answerGoal(a, '/speech/say', '/speech/say/result'))['text'], 'はい');
      expect(llm.requests.length, 1);
      expect((llm.requests.first.$2['messages'] as List).last['content'], 'ねえ');
      await e.close();
    });

    test('an extension answers a recording by its id, once', () async {
      await use([for (var i = 0; i < 5; i++) openAiText('はい')]);
      server.speech.config.patch({'source': 'extension'});
      final e = await ext(server);
      await e.drain();
      Future<String> record() async {
        a.send(pub('/speech/audio', {'data': 'AAAA'}));
        return (await waitFor(e, '/speech/audio'))['msg']['id'] as String;
      }

      void answer(Map<String, Object?> msg) => e.send(pub('/speech_to_text', msg));

      answer({'text': '録音の前'});
      final first = await record();
      final second = await record();
      expect(first, isNot(second));
      answer({'text': 'id なし'});
      answer({'text': '知らない id', 'id': 'stt-0'});
      answer({'text': 'ふたつめ', 'id': second}); // not mixed up with the first
      for (var i = 0; i < 5; i++) {
        answer({'text': 'もう一度$i', 'id': second});
      }
      await answerGoal(a, '/speech/say', '/speech/say/result');
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(llm.requests.length, 1);
      expect((llm.requests.first.$2['messages'] as List).last['content'], 'ふたつめ');
      answer({'text': '', 'id': first, 'error': 'no model'});
      expect((await answerGoal(a, '/speech/say', '/speech/say/result'))['text'], server.llm.config.failureLine);
      expect(llm.requests.length, 1);
      await e.close();
    });

    test('a recording only sent out has no id; what was heard still reaches the web', () async {
      await use([openAiText('x')]); // the phone is the source
      final e = await ext(server);
      final w = await web(server);
      await e.drain();
      a.send(pub('/speech/audio', {'data': 'AAAA'}));
      expect((await waitFor(e, '/speech/audio'))['msg'], {'data': 'AAAA'});
      e.send(pub('/speech_to_text', {'id': '', 'text': 'ねえ', 'error': ''}));
      expect((await waitFor(w, '/speech_to_text'))['msg']['text'], 'ねえ');
      expect(llm.requests, isEmpty);
      await e.close();
      await w.close();
    });

    test('an answer that comes too late is not taken', () {
      var now = DateTime(2026);
      final s = SpeechInput(log: (_) {}, now: () => now);
      s.config.patch({'source': 'extension'});
      final id = s.askExtension()!;
      now = now.add(SpeechInput.answerWithin + const Duration(seconds: 1));
      expect(s.takeAnswer(id), isFalse);
      s.close();
    });

    test('text from an extension (/llm/prompt) is answered; /llm/response goes to web and ext', () async {
      await use([openAiText('こんばんは')]);
      final w = await web(server);
      final e = await ext(server);
      await w.drain();
      await e.drain();
      e.send(pub('/llm/prompt', {'text': 'こんばんは'}));
      expect((await answerGoal(a, '/speech/say', '/speech/say/result'))['text'], 'こんばんは');
      for (final c in [w, e]) {
        expect(data(await waitFor(c, '/llm/response')),
            {'prompt': 'こんばんは', 'via': 'text', 'text': 'こんばんは', 'ok': true});
      }
      await w.close();
      await e.close();
    });

    test('an id on /llm/prompt comes back, and the same one is answered once', () async {
      await use([openAiText('A'), openAiText('B'), openAiText('C')]);
      final w = await web(server), e = await ext(server), other = await ext(server);
      for (final c in [w, e, other]) {
        await c.drain();
      }
      void ask(TestWs c, String id, String text) =>
          c.send(pub('/llm/prompt', {'id': id, 'text': text}));
      ask(e, 'a1', '前に進んで');
      ask(e, 'a1', '前に進んで'); // again while it is being answered
      expect((await answerGoal(a, '/speech/say', '/speech/say/result'))['text'], 'A');
      final full = {'id': 'a1', 'prompt': '前に進んで', 'via': 'text', 'text': 'A', 'ok': true};
      expect(data(await waitFor(e, '/llm/response')), full);
      for (final c in [w, other]) {
        expect(data(await waitFor(c, '/llm/response')), {...full}..remove('id')); // only the one that asked gets it
      }
      ask(e, 'a1', '前に進んで'); // again afterwards: the same answer, to it only
      expect(data(await waitFor(e, '/llm/response')), full);
      expect(llm.requests.length, 1);
      ask(other, 'a1', 'ほかの人'); // another program may use the same id
      expect((await answerGoal(a, '/speech/say', '/speech/say/result'))['text'], 'B');
      expect(data(await waitFor(other, '/llm/response'))['id'], 'a1');
      ask(e, 'a2', '前に進んで'); // the same words with a new id
      expect((await answerGoal(a, '/speech/say', '/speech/say/result'))['text'], 'C');
      expect(llm.requests.length, 3);
      expect([for (var i = 0; i < 2; i++) data(await waitFor(w, '/llm/response'))['text']], ['B', 'C']); // A only once
      for (final c in [w, e, other]) {
        await c.close();
      }
    });

    test('a request turned away may be sent again with its id; an id is forgotten in time', () async {
      await use([openAiText('A'), openAiText('B')], {'enabled': false});
      var now = DateTime(2026);
      final sent = <AgentReply>[];
      final inbox = LlmInbox(server.llm.agent, log: (_) {}, resend: sent.add, now: () => now);
      final ask = LlmInput('やあ', 'x');
      await inbox.take('p', ask);
      server.llm.config.patch({'enabled': true});
      final done = inbox.take('p', ask);
      await answerGoal(a, '/speech/say', '/speech/say/result');
      await done;
      await inbox.take('p', ask);
      expect((sent.single.id, sent.single.text, llm.requests.length), ('x', 'A', 1));
      now = now.add(LlmInbox.rememberFor + const Duration(seconds: 1));
      final again = inbox.take('p', ask);
      await answerGoal(a, '/speech/say', '/speech/say/result');
      await again;
      expect(llm.requests.length, 2);
      expect(LlmInput.parse(const {'id': 'x'}), isNull); // no text
    });

    test('speech is recognised with the LLM off, and only told', () async {
      await use([openAiText('x')], {'enabled': false});
      server.speech.config.patch({'source': 'extension'});
      final w = await web(server), e = await ext(server);
      a.send(pub('/speech/audio', {'data': 'AAAA'}));
      final id = (await waitFor(e, '/speech/audio'))['msg']['id'];
      e.send(pub('/speech_to_text', {'text': 'ねえ', 'id': id}));
      expect((await waitFor(w, '/speech_to_text'))['msg']['text'], 'ねえ');
      server.speech.config.patch({'source': 'api', 'url': 'http://127.0.0.1:9/v1'});
      a.send(pub('/speech/audio', {'data': base64Encode([1, 2, 3])}));
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(w.inbox.where((f) => f['op'] == 'notice' && f['source'] == 'speech').length, 1);
      expect(a.inbox.where((f) => f['topic'] == '/speech/say'), isEmpty);
      expect(llm.requests, isEmpty);
      await w.close();
      await e.close();
    });

    test('POST /llm/chat: the reply comes back; speak false keeps the robot quiet', () async {
      await use([openAiText('静かに答えます')]);
      final (s, r) = await http('POST', server.port, '/llm/chat', body: {'text': 'しずかに', 'speak': false});
      expect(s, 200);
      expect(r, {'prompt': 'しずかに', 'via': 'text', 'text': '静かに答えます', 'ok': true});
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(a.inbox.where((f) => f['topic'] == '/speech/say'), isEmpty);
      expect((await http('POST', server.port, '/llm/chat', body: {'text': ''})).$1, 400);
      server.llm.config.patch({'enabled': false});
      expect((await http('POST', server.port, '/llm/chat', body: {'text': 'x'})).$1, 409);
    });

    test('an outside service: the recording goes to the transcription API and what it heard is answered', () async {
      await use([openAiText('聞こえたよ')]);
      final stt = await HttpServer.bind('127.0.0.1', 0);
      final asked = <(String, String, String)>[];
      stt.listen((req) async {
        final body = latin1.decode(await req.fold<List<int>>([], (b, d) => b..addAll(d)));
        asked.add((req.uri.path, req.headers.value('authorization') ?? '', body));
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode({'text': ' こんにちは '}));
        await req.response.close();
      });
      server.speech.config.patch({'source': 'api', 'url': 'http://127.0.0.1:${stt.port}/v1', 'model': 'whisper-1', 'api_key': 'k'});
      final w = await web(server);
      await w.drain();
      hear('電話の認識は使わない');
      a.send(pub('/speech/audio', {'data': base64Encode(utf8.encode('RIFF-fake-wav')), 'language': 'en_US'}));
      expect((await answerGoal(a, '/speech/say', '/speech/say/result'))['text'], '聞こえたよ');
      expect((await waitFor(w, '/speech_to_text'))['msg'], {'text': '電話の認識は使わない'}); // shown, not answered
      expect((await waitFor(w, '/speech_to_text'))['msg'], {'text': 'こんにちは'});
      expect(llm.requests.length, 1);
      expect((llm.requests.first.$2['messages'] as List).last['content'], 'こんにちは');
      final (path, auth, body) = asked.single;
      expect(path, '/v1/audio/transcriptions');
      expect(auth, 'Bearer k');
      expect(body, contains('name="model"\r\n\r\nwhisper-1'));
      expect(body, contains('name="language"\r\n\r\nen'));
      expect(body, contains('filename="speech.wav"'));
      expect(body, contains('RIFF-fake-wav'));
      await w.close();
      await stt.close(force: true);
    });

    test('a recording withheld from extensions (/speech/audio) still reaches the server', () async {
      await use([openAiText('うん')]);
      final stt = await HttpServer.bind('127.0.0.1', 0);
      stt.listen((req) async {
        await req.drain<void>();
        req.response.write(jsonEncode({'text': 'ねえ'}));
        await req.response.close();
      });
      server.speech.config.patch({'source': 'api', 'url': 'http://127.0.0.1:${stt.port}/v1'});
      server.withheld = {'/speech/audio'};
      final e = await ext(server);
      await e.drain();
      a.send(pub('/speech/audio', {'data': base64Encode([1, 2, 3])}));
      expect((await answerGoal(a, '/speech/say', '/speech/say/result'))['text'], 'うん');
      expect(e.inbox.where((f) => f['topic'] == '/speech/audio'), isEmpty);
      await e.close();
      await stt.close(force: true);
    });

    test('the outside service failing: the robot says it cannot reach its brain', () async {
      await use([]);
      server.speech.config.patch({'source': 'api', 'url': 'http://127.0.0.1:9/v1'});
      a.send(pub('/speech/audio', {'data': base64Encode([1, 2, 3])}));
      expect((await answerGoal(a, '/speech/say', '/speech/say/result'))['text'], LlmConfig.failureLines['ja']);
      expect(llm.requests, isEmpty);
    });

    test('when the LLM fails, the robot says so', () async {
      await use([
        {'_status': 500}
      ]);
      hear('こんにちは');
      expect((await answerGoal(a, '/speech/say', '/speech/say/result'))['text'], LlmConfig.failureLines['ja']);
    });

    test('stops after max_steps rounds of tool calls', () async {
      await use([
        openAiCall('get_status', {}),
        openAiCall('get_status', {}),
        openAiCall('get_status', {}),
      ], {'max_steps': 2, 'language': 'en'});
      hear('loop');
      expect((await answerGoal(a, '/speech/say', '/speech/say/result'))['text'], LlmConfig.tooManyStepsLines['en']);
      expect(llm.requests.length, 2);
    });

    test('the system prompt is the default for the language unless set', () async {
      await use([openAiText('a'), openAiText('b')]);
      hear('1');
      await answerGoal(a, '/speech/say', '/speech/say/result');
      expect((llm.requests[0].$2['messages'] as List).first['content'], LlmConfig.defaultPrompts['ja']);
      server.llm.config.patch({'system_prompt': 'be brief'});
      hear('2');
      await answerGoal(a, '/speech/say', '/speech/say/result');
      expect((llm.requests[1].$2['messages'] as List).first['content'], 'be brief');
    });
  });

  group('history', () {
    LlmMessage u(String t) => LlmMessage.user(t);
    test('keeps the last exchanges, never cutting a tool call from its result', () {
      final h = [
        u('1'),
        LlmMessage.assistant('', [ToolCall('a', 'x', {})]),
        LlmMessage.tool('a', 'x', 'r'),
        LlmMessage.assistant('ok'),
        u('2'),
        LlmMessage.assistant('b'),
        u('3'),
      ];
      trimHistory(h, 2);
      expect([for (final m in h) m.text], ['2', 'b', '3']);
      trimHistory(h, 0);
      expect(h, isEmpty);
    });

    test('no more than maxPerMinute are asked in a minute, and only maxWaiting wait', () async {
      var now = DateTime(2026, 1, 1);
      final cfg = LlmConfig()..patch({'enabled': true, 'url': 'http://127.0.0.1:1/v1', 'model': 'm'});
      final tools = ToolExecutor(_NoHost());
      final agent = Agent(
          tools: tools, config: () => cfg, log: (_) {}, makeClient: (_) => _EchoClient(), now: () => now);
      final burst = await Future.wait([for (var i = 0; i < 6; i++) agent.hear('$i', via: 'text')]);
      expect([for (final r in burst) r!.ok], [true, true, true, true, false, false]); // 1 answered + 3 waiting
      for (var i = 4; i < Agent.maxPerMinute; i++) {
        expect((await agent.hear('$i', via: 'text'))!.ok, isTrue);
      }
      expect((await agent.hear('x', via: 'text'))!.error, contains('in a minute'));
      now = now.add(const Duration(minutes: 1));
      expect((await agent.hear('y', via: 'text'))!.ok, isTrue);
      tools.close();
    });

    test('is forgotten after the silence', () async {
      var now = DateTime(2026, 1, 1);
      final cfg = LlmConfig()
        ..patch({'enabled': true, 'url': 'http://127.0.0.1:1/v1', 'model': 'm', 'history_reset_min': 5});
      final tools = ToolExecutor(_NoHost());
      final agent = Agent(
          tools: tools, config: () => cfg, log: (_) {}, makeClient: (_) => _EchoClient(), now: () => now);
      await agent.hear('a');
      expect(agent.history.length, 2);
      now = now.add(const Duration(minutes: 4));
      await agent.hear('b');
      expect(agent.history.length, 4);
      now = now.add(const Duration(minutes: 6));
      await agent.hear('c');
      expect([for (final m in agent.history) m.text], ['c', 'echo c']);
      tools.close();
    });
  });

  group('MCP server', () {
    late Server server;
    setUp(() async => server = await startServer());
    tearDown(() => server.stop());

    Future<(int, Map<String, dynamic>)> rpc(String method, [Map<String, dynamic>? params, Object? id = 1]) =>
        http('POST', server.port, '/mcp', body: {
          'jsonrpc': '2.0',
          if (id != null) 'id': id,
          'method': method,
          if (params != null) 'params': params,
        });

    test('initialize, tools/list and tools/call', () async {
      final (s1, init) = await rpc('initialize', {'protocolVersion': '2025-06-18', 'capabilities': {}});
      expect(s1, 200);
      expect(init['result']['protocolVersion'], '2025-06-18');
      expect(init['result']['capabilities'], {
        'tools': {'listChanged': false}
      });
      expect((await rpc('notifications/initialized', null, null)).$1, 202);
      final (_, list) = await rpc('tools/list');
      final tools = list['result']['tools'] as List;
      expect([for (final t in tools) t['name']], ['say', 'set_expression', 'get_status']);
      expect(tools.first.containsKey('_meta'), isFalse);
      final (_, call) = await rpc('tools/call', {'name': 'get_status', 'arguments': {}});
      expect(call['result']['isError'], isFalse);
      expect(jsonDecode(call['result']['content'][0]['text'] as String), containsPair('robot_connected', false));
      final (_, say) = await rpc('tools/call', {'name': 'say', 'arguments': {'text': 'hi'}});
      expect(say['result']['isError'], isTrue); // no app
      expect(say['result']['content'][0]['text'], startsWith('rejected: ${ToolReason.nobodyThere}'));
    });

    test('a picture from an extension\'s tool: to MCP while tools may see the camera; else left out, and why', () async {
      final e = await ext(server);
      e.send(toolsFrame([tool('wrist_photo', meta: {'smabo/moves': false})]));
      await waitFor(e, '/tools/status');
      Future<Map<String, dynamic>> callIt(Map<String, dynamic> answer) async {
        final going = rpc('tools/call', {'name': 'wrist_photo', 'arguments': {}});
        final c = data(await waitFor(e, '/tools/call'));
        e.send(pub('/tools/result', {'id': c['id'], 'status': 'succeeded', ...answer}));
        return (await going).$2['result'] as Map<String, dynamic>;
      }

      const pic = {'content': 'the gripper holds the cup', 'image_mime': 'image/jpeg', 'image_data': 'AAAA'};
      final no = await callIt(pic);
      expect((no['content'] as List).map((c) => c['type']), ['text']);
      expect(no['content'][0]['text'], contains('left out: the settings do not allow tools to see pictures'));
      await server.llm.changePermissions({'allow_camera': true});
      final yes = await callIt(pic);
      expect(yes['content'], [
        {'type': 'text', 'text': 'the gripper holds the cup'},
        {'type': 'image', 'data': 'AAAA', 'mimeType': 'image/jpeg'},
      ]);
      final big = await callIt({'image_mime': 'image/png', 'image_data': 'A' * (ToolExecutor.maxImageBase64 + 4)});
      expect(big['content'].single['text'], contains('larger than 2 MB'));
      final odd = await callIt({'image_mime': 'text/html', 'image_data': 'AAAA'});
      expect(odd['content'].single['text'], contains('not a picture'));
      await e.close();
    });

    test('unknown tools and methods are JSON-RPC errors', () async {
      expect((await rpc('tools/call', {'name': 'fly'})).$2['error']['code'], -32602);
      expect((await rpc('resources/list')).$2['error']['code'], -32601);
    });

    test('GET is not offered and other sites are refused', () async {
      expect((await http('GET', server.port, '/mcp')).$1, 405);
      final (status, _) = await http('POST', server.port, '/mcp',
          body: {'jsonrpc': '2.0', 'id': 1, 'method': 'ping'}, headers: {'origin': 'http://evil.example'});
      expect(status, 403);
      final (ok, _) = await http('POST', server.port, '/mcp',
          body: {'jsonrpc': '2.0', 'id': 1, 'method': 'ping'}, headers: {'origin': 'http://localhost:5173'});
      expect(ok, 200);
    });
  });

  group('settings API', () {
    late Server server;
    late Directory dir;
    setUp(() async {
      server = await startServer();
      dir = await Directory.systemTemp.createTemp('llm');
    });
    tearDown(() async {
      await server.stop();
      await dir.delete(recursive: true);
    });

    test('the API key is written, saved and never shown', () async {
      final store = FileLlmConfigStore('${dir.path}/llm.json');
      await server.llm.useStore(store);
      final (s0, before) = await http('GET', server.port, '/llm/config');
      expect(s0, 200);
      expect(before['api_key_set'], isFalse);
      expect(before.containsKey('api_key'), isFalse);
      expect(before['api_key_hint'], '');
      final (s1, after) =
          await http('POST', server.port, '/llm/config', body: {'kind': 'claude', 'model': 'm', 'api_key': 'sk-test-secret-wxyz'});
      expect(s1, 200);
      expect(after['api_key_set'], isTrue);
      expect(after['api_key_hint'], 'wxyz');
      final (_, stt) = await http('POST', server.port, '/speech/config', body: {'source': 'api', 'url': 'https://stt.example/v1', 'api_key': 'short'});
      expect(stt, {'source': 'api', 'url': 'https://stt.example/v1', 'model': '', 'api_key_set': true, 'api_key_hint': ''});
      expect((await http('GET', server.port, '/speech/config')).$2, stt);
      expect((await http('POST', server.port, '/speech/config', body: {'source': 'cloud'})).$1, 400);
      expect((await http('POST', server.port, '/llm/config', body: {'stt': 'api'})).$1, 400); // not the LLM's
      expect(jsonEncode(after), isNot(contains('secret')));
      expect((await store.load())!['api_key'], 'sk-test-secret-wxyz');
      if (!Platform.isWindows) {
        expect((await File(store.path).stat()).modeString(), 'rw-------');
      }
      final server2 = await startServer();
      await server2.llm.useStore(store);
      expect(server2.llm.config.model, 'm');
      expect((server2.speech.config.source, server2.speech.config.apiKey), ('api', 'short')); // saved as before, with the LLM's
      await server2.stop();
    });

    test('what the tools may do is set apart from the LLM, and saved as before', () async {
      final store = FileLlmConfigStore('${dir.path}/llm.json');
      await store.save({'enabled': false, 'allow_motion': true}); // an earlier version's file
      await server.llm.useStore(store);
      Future<(int, Map<String, dynamic>)> set(Object b) => http('POST', server.port, '/tools/config', body: b);
      const before = {'allow_motion': true, 'allow_camera': false, 'allow_location': false};
      expect(await http('GET', server.port, '/tools/config').then((r) => r.$2), before);
      expect((await set({'allow_camera': true, 'allow_motion': 'no'})).$1, 400);
      expect((await set({'enabled': true})).$1, 400);
      expect((await set([])).$1, 400);
      expect(server.llm.tools.permissions.toJson(), before);
      expect(await set({'allow_camera': true}).then((r) => r.$2), {...before, 'allow_camera': true});
      expect((await http('GET', server.port, '/llm/config')).$2.keys.where((k) => k.startsWith('allow')), isEmpty);
      expect((await http('POST', server.port, '/llm/config', body: {'allow_motion': false})).$1, 400);
      expect((await http('POST', server.port, '/llm/config', body: {'language': 'en'})).$1, 200);
      final saved = (await store.load())!; // kept whichever of the settings was saved last
      expect((saved['allow_motion'], saved['allow_camera']), (true, true));
    });

    test('a required field cannot be left empty, and the LLM cannot be turned on without them', () async {
      Future<(int, Map<String, dynamic>)> set(Map<String, dynamic> b) => http('POST', server.port, '/llm/config', body: b);
      expect((await set({'enabled': true})).$2['message'], 'no address');
      expect((await set({'kind': 'openai', 'url': 'http://a.example/v1', 'model': ''})).$2['message'], 'no model');
      expect((await set({'kind': 'claude', 'model': 'm'})).$2['message'], 'no API key');
      expect((await http('POST', server.port, '/speech/config', body: {'source': 'api'})).$2['message'], 'no speech-to-text address');
      expect(server.llm.config.url, '');
      expect((await set({'language': 'en'})).$1, 200); // unrelated settings can be changed
      expect((await set({'enabled': false})).$1, 200);
      expect((await set({'kind': 'openai', 'url': 'http://a.example/v1', 'model': 'm'})).$1, 200);
      expect((await set({'enabled': true})).$1, 200);
    });

    test('a key is not sent to another server, and can always be removed', () async {
      final c = server.llm.config;
      expect(c.patch({'url': 'https://a.example/v1', 'model': 'm', 'api_key': 'k'}), isNull);
      expect(c.patch({'url': 'https://a.example/v2'}), isNull);
      expect(c.apiKey, 'k');
      expect(c.patch({'url': 'https://b.example/v1'}), isNull);
      expect(c.apiKey, '');
      final sp = server.speech.config;
      expect(sp.patch({'source': 'api', 'url': 'https://a.example/v1', 'api_key': 'k'}), isNull);
      expect(sp.patch({'url': 'https://b.example/v1'}), isNull);
      expect(sp.apiKey, '');
      expect(c.patch({'kind': 'claude', 'url': '', 'model': 'm', 'api_key': 'k', 'enabled': true}), isNull);
      expect(c.patch({'api_key': ''}), isNull);
      expect((c.apiKey, c.enabled), ('', false));
    });

    test('a wrong value changes nothing', () async {
      final (s, body) = await http('POST', server.port, '/llm/config', body: {'model': 'x', 'max_steps': 0});
      expect(s, 400);
      expect(body['message'], contains('max_steps'));
      expect(server.llm.config.model, '');
    });

    test('the test reports what is missing', () async {
      final (_, r) = await http('POST', server.port, '/llm/test');
      expect(r, {'ok': false, 'error': 'no address'});
    });

    test('the test calls get_status through the LLM', () async {
      final llm = FakeLlm([openAiCall('get_status', {}), openAiText('マイコンはつながっていません')]);
      await llm.start();
      server.llm.config.patch({'url': 'http://127.0.0.1:${llm.port}/v1', 'model': 'm'});
      final (_, r) = await http('POST', server.port, '/llm/test');
      expect(r, {'ok': true, 'text': 'マイコンはつながっていません', 'tool_call_ok': true});
      await llm.close();
    });
  });
}

class _NoHost implements ToolHost {
  @override
  void send(String topic, String frame) {}
  @override
  bool answers(String command) => false;
  @override
  String? urlOf(String command) => null;
  @override
  Future<Map<String, dynamic>> status() async => {};
  @override
  bool get robotConnected => false;
  @override
  bool get drivenFromBrowser => false;
  @override
  bool get emergencyStopped => false;
  @override
  void log(String message) {}
}

class _EchoClient implements LlmClient {
  @override
  Future<LlmReply> generate(String system, List<LlmMessage> history, List<ToolDef> tools) async =>
      LlmReply('echo ${history.last.text}', []);
  @override
  void close() {}
}
