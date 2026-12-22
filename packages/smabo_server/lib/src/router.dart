/// The core of the server: hands what is published to every connection that asked
/// for the topic (`subscribe`), never back to the sender. It knows topics, not
/// what they mean or who is connected.
///
/// The parts that do something with a topic ([on]) and with a connection that
/// goes ([onLeave]) register themselves; the router does not know them.
library;

import 'dart:async';
import 'dart:convert';

import 'conn.dart';
import 'frames.dart' as frames;
import 'protocol.g.dart';

/// What to do with a topic that came: true hands it on, false keeps it here.
typedef Handler = bool Function(Conn from, Map<String, dynamic> msg, Map<String, dynamic> frame);

class Router {
  Router(this.log);
  final void Function(String) log;

  final Set<Conn> clients = {};
  final Map<String, List<Handler>> _handlers = {};
  final List<void Function(Conn)> _leaving = [];

  /// The last message of a topic, for whoever asks later: topic → (its sender, null: the server; frame).
  final Map<String, (Conn?, String)> _kept = {};

  /// Topics what the phone's user chose not to send out: only those for whom
  /// [stays] is true get them.
  Set<String> withheld = {};
  bool Function(Conn) stays = (_) => false;

  /// Who is connected, or what they send and read, changed.
  void Function()? onChanged;

  void on(String topic, Handler handler) => (_handlers[topic] ??= []).add(handler);
  void onLeave(void Function(Conn) handler) => _leaving.add(handler);

  /// Whether someone asked for [topic].
  bool asked(String topic, {Conn? besides}) => clients.any((c) => !identical(c, besides) && c.subs.contains(topic));

  // ── joining and leaving ─────────────────────────────────────────────────
  void join(Conn c) {
    clients.add(c);
    log('${c.remote} connected (total=${clients.length})');
    _changed();
  }

  void leave(Conn c) {
    if (!clients.remove(c)) return;
    log('${c.name} disconnected (total=${clients.length})');
    _kept.removeWhere((_, k) => identical(k.$1, c));
    for (final f in _leaving) {
      f(c);
    }
    _changed();
  }

  // ── what a client sends ─────────────────────────────────────────────────
  /// A rosbridge frame from [c] with one of the ops for topics; false when it is another op.
  bool take(Conn c, Map<String, dynamic> frame) {
    final op = frame['op'], topic = frame['topic'];
    if (!const {'publish', 'subscribe', 'unsubscribe', 'advertise', 'unadvertise'}.contains(op)) return false;
    if (topic is! String) return true;
    switch (op) {
      case 'publish':
        _published(c, topic, frame);
      case 'subscribe':
        _subscribe(c, topic);
      case 'unsubscribe':
        if (c.subs.remove(topic)) _changed();
      case 'advertise':
        if (c.adverts.length < _maxTopics) c.adverts.add(topic);
      case 'unadvertise':
        c.adverts.remove(topic);
    }
    return true;
  }

  static const _maxTopics = 1000;

  void _subscribe(Conn c, String topic) {
    if (ServerTables.serverReads.contains(topic)) {
      _refuse(c, topic, 'may not read');
      return;
    }
    if (c.subs.length >= _maxTopics || !c.subs.add(topic)) return;
    final kept = _kept[topic];
    if (kept != null && _may(c, topic)) c.send(kept.$2);
    _changed();
  }

  void _published(Conn c, String topic, Map<String, dynamic> frame) {
    if (ServerTables.serverOnly.contains(topic)) {
      _refuse(c, topic, 'may not send');
      return;
    }
    if (c.noteSent(topic)) _changed();
    var handOn = !ServerTables.serverReads.contains(topic);
    final msg = frames.msgOf(frame);
    for (final f in _handlers[topic] ?? const <Handler>[]) {
      if (!f(c, msg, frame)) handOn = false;
    }
    if (!handOn) return;
    final text = jsonEncode(frame);
    if (ServerTables.kept.contains(topic)) _kept[topic] = (c, text);
    send(topic, text, from: c);
  }

  void _refuse(Conn c, String topic, String what) {
    if (c.refused.length < 50 && c.refused.add('$what $topic')) log('${c.name} $what $topic; dropped');
  }

  // ── what goes out ───────────────────────────────────────────────────────
  bool _may(Conn c, String topic) => !withheld.contains(topic) || stays(c);

  /// [text] (a publish of [topic]) to everyone who asked for it, not back to [from].
  void send(String topic, String text, {Conn? from}) {
    for (final c in clients.toList()) {
      if (!identical(c, from)) sendTo(c, topic, text);
    }
  }

  /// [text] (a publish of [topic]) to [c], if it asked for it.
  void sendTo(Conn c, String topic, String text) {
    if (c.subs.contains(topic) && _may(c, topic)) c.send(text);
  }

  /// What the server itself says on [topic]: sent when it changed, and kept for
  /// whoever asks later. Null: not known any more.
  void keep(String topic, String? text) {
    if (text == null) {
      _kept.remove(topic);
    } else if (_kept[topic]?.$2 != text) {
      _kept[topic] = (null, text);
      send(topic, text);
    }
  }

  // ── who is there ────────────────────────────────────────────────────────
  Timer? _telling;

  /// Told a moment later: a program asks for many topics at once.
  void _changed() => _telling ??= Timer(const Duration(milliseconds: 100), () {
        _telling = null;
        onChanged?.call();
      });
  void changed() => _changed();

  void close() => _telling?.cancel();
}
