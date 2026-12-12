// One browser drives at a time (ported from the earlier Python server's tests).
import 'dart:convert';

import 'package:smabo_hub/smabo_hub.dart';
import 'package:test/test.dart';

import 'helpers.dart';

const stop = {
  'op': 'publish',
  'topic': '/web/cmd_vel',
  'msg': {'linear': {'x': 0, 'y': 0, 'z': 0}, 'angular': {'x': 0, 'y': 0, 'z': 0}}
};
const cmd = {
  'op': 'publish',
  'topic': '/web/cmd_vel',
  'msg': {'linear': {'x': 0.3, 'y': 0, 'z': 0}, 'angular': {'x': 0, 'y': 0, 'z': 0}}
};

List<Map> controls(List<Map<String, dynamic>> f) => [for (final x in f) if (x['event'] == 'control') x];
List<num> cmdX(List<Map<String, dynamic>> f) =>
    [for (final x in f) if (x['topic'] == '/cmd_vel') (x['msg'] as Map)['linear']['x'] as num];

void main() {
  test('first command claims and others are refused', () {
    final c = Control();
    expect(c.allow('a', 'PC1'), (true, true));
    expect(c.allow('a', 'PC1'), (true, false));
    expect(c.allow('b', 'PC2'), (false, false));
    expect(jsonDecode(c.notice('b')), {'op': 'notice', 'event': 'control', 'holder': 'PC1', 'you': false});
    expect(jsonDecode(c.notice('a'))['you'], true);
  });

  test('take over and release', () {
    final c = Control();
    c.allow('a', 'PC1');
    expect(c.claim('b', 'PC2'), true);
    expect(c.allow('a', 'PC1'), (false, false));
    expect(c.release('a'), false);
    expect(c.release('b'), true);
    expect(jsonDecode(c.notice('a'))['holder'], null);
    expect(c.allow('a', 'PC1'), (true, true));
  });

  test('stop is a zero /cmd_vel', () {
    const zero = {'linear': {'x': 0, 'y': 0, 'z': 0}, 'angular': {'x': 0.0, 'y': 0, 'z': 0}};
    expect(isStop({'topic': '/cmd_vel', 'msg': zero}), true);
    expect(isStop({'topic': '/cmd_vel', 'msg': {}}), true);
    expect(isStop({'topic': '/cmd_vel', 'msg': {'linear': {'x': 0.1}}}), false);
    expect(isStop({'topic': '/servo/command', 'msg': zero}), false);
    expect(isStop({'topic': '/cmd_vel', 'msg': {'linear': {'x': 'fast'}}}), false);
  });

  test('two browsers over the hub', () async {
    final hub = await startHub();
    addTearDown(hub.stop);
    final e = await esp32(hub);
    final a = await web(hub);
    final b = await web(hub);
    await e.drain(50);
    a.send(pub('/web/ping', {'data': 'x'}));
    expect(controls(await a.drain()).last, {'op': 'notice', 'event': 'control', 'holder': null, 'you': false});
    await b.drain(0);

    a.send(cmd);
    expect(cmdX(await e.drain()), [0.3]);
    expect(controls(await a.drain()).last['you'], true);
    expect(controls(await b.drain()).last, {'op': 'notice', 'event': 'control', 'holder': 'browser 1', 'you': false});

    b.send(cmd);
    expect(cmdX(await e.drain()), isEmpty);
    b.send(stop);
    expect(cmdX(await e.drain()), [0]);
    expect(controls(await b.drain()), isEmpty);

    b.send({'op': 'control', 'action': 'claim'});
    expect(cmdX(await e.drain()), [0.0]);
    expect(controls(await b.drain()).last['you'], true);
    expect(controls(await a.drain()).last['holder'], 'browser 2');
    a.send(cmd);
    b.send(cmd);
    expect(cmdX(await e.drain()), [0.3]);

    await b.close();
    expect(cmdX(await e.drain()), [0.0]);
    expect(controls(await a.drain()).last['holder'], null);
  });
}
