/// The hub's HTTP API for smabo-web: the device relay, so a browser needs
/// only the hub's address to change the ESP32's and the phone's settings.
///
///   *      /devices/{app|esp32}/{path} forwarded to that device's REST API
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';

import 'hub.dart';

const deviceRoles = ['app', 'esp32'];
const relayTimeout = Duration(seconds: 5);
const _forwardRequestHeaders = ['content-type', 'accept'];

const _cors = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Methods': 'GET, POST, PATCH, DELETE, OPTIONS',
  'Access-Control-Allow-Headers': 'Content-Type',
  'Access-Control-Max-Age': '600',
};

class _HttpError implements Exception {
  _HttpError(this.status, this.reason, this.message);
  final int status;
  final String reason;
  final String message;
}

class Gateway {
  Gateway(this.hub);
  final Hub hub;
  final HttpClient _client = HttpClient()..connectionTimeout = relayTimeout;

  void close() => _client.close(force: true);

  /// Handle [req] if it is one of the API routes; false otherwise.
  Future<bool> handle(HttpRequest req) async {
    final seg = req.uri.pathSegments;
    final isApi = seg.isNotEmpty && seg[0] == 'devices';
    if (req.method == 'OPTIONS') {
      _cors.forEach(req.response.headers.set);
      req.response.statusCode = HttpStatus.noContent;
      await req.response.close();
      return true;
    }
    if (!isApi) return false;
    _cors.forEach(req.response.headers.set);
    try {
      await _relay(req);
    } on _HttpError catch (e) {
      await _json(req, e.status, {'error': e.reason, 'message': e.message});
    }
    return true;
  }

  Future<void> _json(HttpRequest req, int status, Object body) async {
    req.response.statusCode = status;
    req.response.headers.contentType = ContentType.json;
    req.response.write(jsonEncode(body));
    await req.response.close();
  }

  // ── device relay ─────────────────────────────────────────────────────────
  Future<void> _relay(HttpRequest req) async {
    final seg = req.uri.pathSegments;
    final role = seg.length > 1 ? seg[1] : '';
    if (!deviceRoles.contains(role)) {
      throw _HttpError(404, 'no_device', "Devices are 'app' and 'esp32'");
    }
    final base = hub.deviceUrl(role);
    if (base == null) {
      final label = role == 'app' ? 'phone' : 'ESP32';
      throw _HttpError(504, 'device_offline', 'The $label is not connected to the hub');
    }
    final tail = seg.skip(2).join('/');
    var url = '${base.replaceAll(RegExp(r'/+$'), '')}/$tail';
    if (req.uri.query.isNotEmpty) url += '?${req.uri.query}';
    final body = await req.fold<List<int>>(<int>[], (a, b) => a..addAll(b));
    try {
      final out = await _client.openUrl(req.method, Uri.parse(url)).timeout(relayTimeout);
      for (final h in _forwardRequestHeaders) {
        final v = req.headers.value(h);
        if (v != null) out.headers.set(h, v);
      }
      out.contentLength = body.length;
      out.add(body);
      final resp = await out.close().timeout(relayTimeout);
      final bytes = await resp.fold<List<int>>(<int>[], (a, b) => a..addAll(b)).timeout(relayTimeout);
      req.response.statusCode = resp.statusCode;
      final ct = resp.headers.value('content-type');
      if (ct != null) req.response.headers.set('content-type', ct);
      req.response.add(bytes);
      await req.response.close();
      hub.restRelayed(role, true);
    } on _HttpError {
      rethrow;
    } catch (e) {
      hub.log('relay to $url failed: $e');
      hub.restRelayed(role, false);
      throw _HttpError(504, 'device_unreachable', 'The device did not answer');
    }
  }
}

const _types = {
  'html': 'text/html; charset=utf-8',
  'js': 'text/javascript; charset=utf-8',
  'mjs': 'text/javascript; charset=utf-8',
  'css': 'text/css; charset=utf-8',
  'json': 'application/json',
  'svg': 'image/svg+xml',
  'png': 'image/png',
  'jpg': 'image/jpeg',
  'jpeg': 'image/jpeg',
  'gif': 'image/gif',
  'webp': 'image/webp',
  'ico': 'image/x-icon',
  'woff': 'font/woff',
  'woff2': 'font/woff2',
  'wasm': 'application/wasm',
  'stl': 'model/stl',
  'glb': 'model/gltf-binary',
  'txt': 'text/plain; charset=utf-8',
};

/// Serve a file of smabo-web's `dist/` (index.html for `/` and unknown paths).
/// smabo-web's built files: a `dist/` folder, or the release zip that
/// smabo-app bundles (tools/fetch_web.sh).
abstract class WebFiles {
  /// The file at [rel] ('' = index.html), or null.
  Future<List<int>?> read(String rel);

  factory WebFiles.dir(String root) = _DirFiles;

  /// The zip's files, kept in memory (smabo-web is about 1 MB unpacked).
  factory WebFiles.zip(List<int> bytes) {
    final files = <String, List<int>>{};
    for (final f in ZipDecoder().decodeBytes(bytes)) {
      if (f.isFile) files[f.name.replaceFirst(RegExp(r'^\./'), '')] = f.content;
    }
    return _MemoryFiles(files);
  }

  /// A folder, or a .zip file.
  static WebFiles open(String path) =>
      path.toLowerCase().endsWith('.zip') ? WebFiles.zip(File(path).readAsBytesSync()) : WebFiles.dir(path);
}

class _DirFiles implements WebFiles {
  _DirFiles(String root) : root = Directory(root).absolute.path;
  final String root;
  @override
  Future<List<int>?> read(String rel) async {
    final f = File('$root/${rel.isEmpty ? 'index.html' : rel}');
    if (!f.absolute.path.startsWith(root) || !await f.exists()) return null;
    return f.readAsBytes();
  }
}

class _MemoryFiles implements WebFiles {
  _MemoryFiles(this.files);
  final Map<String, List<int>> files;
  @override
  Future<List<int>?> read(String rel) async => files[rel.isEmpty ? 'index.html' : rel];
}

/// GET/HEAD for smabo-web: the file, or index.html for any other path.
Future<void> serveStatic(HttpRequest req, WebFiles web) async {
  final rel = req.uri.pathSegments.where((s) => s.isNotEmpty && s != '.' && s != '..').join('/');
  var name = rel.isEmpty ? 'index.html' : rel;
  var body = await web.read(rel);
  if (body == null) {
    name = 'index.html';
    body = await web.read('');
  }
  if (body == null) {
    req.response.statusCode = HttpStatus.notFound;
    await req.response.close();
    return;
  }
  final ext = name.split('.').last.toLowerCase();
  req.response.headers.set('content-type', _types[ext] ?? 'application/octet-stream');
  req.response.headers.set('cache-control', ext == 'html' ? 'no-cache' : 'max-age=3600');
  req.response.contentLength = body.length;
  if (req.method != 'HEAD') req.response.add(body);
  await req.response.close();
}
