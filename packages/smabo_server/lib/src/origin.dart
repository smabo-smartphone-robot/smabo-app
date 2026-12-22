/// Which web pages may talk to the robot.
///
/// A browser lets any page send requests to an address on the user's network,
/// so a page of some unrelated site could drive the robot or change its
/// settings (cross-site WebSocket hijacking, DNS rebinding). Browsers name the
/// page's site in `Origin` and the name they looked up in `Host`; a page cannot
/// forge either. So:
///
///   * a page is let in when it was served on the local network itself (the
///     server, `npm run dev`, another PC at home) — not from the internet
///   * a request without an Origin (programs, MCP hosts, the robot's own
///     devices) is let in
///   * the Host must be an address or a local name: a public name that points
///     here is DNS rebinding
library;

import 'dart:io';

/// [host] (no port) is an address or a name of the local network.
bool isLocalHost(String host) {
  final h = host.toLowerCase().replaceAll(RegExp(r'^\[|\]$'), '');
  if (h.isEmpty) return false;
  final ip = InternetAddress.tryParse(h);
  if (ip != null) {
    final b = ip.rawAddress;
    if (ip.type == InternetAddressType.IPv6) {
      return ip.isLoopback || (b[0] & 0xfe) == 0xfc || (b[0] == 0xfe && (b[1] & 0xc0) == 0x80);
    }
    return b[0] == 10 ||
        b[0] == 127 ||
        (b[0] == 192 && b[1] == 168) ||
        (b[0] == 172 && b[1] >= 16 && b[1] < 32) ||
        (b[0] == 169 && b[1] == 254) ||
        (b[0] == 100 && b[1] >= 64 && b[1] < 128);
  }
  return !h.contains('.') ||
      const ['.local', '.lan', '.internal', '.localhost', '.home.arpa'].any(h.endsWith);
}

/// Whether a request with these headers may be answered.
bool originAllowed({String? host, String? origin}) {
  final to = _hostOf(host == null ? null : 'http://$host');
  final toAddress = to != null && InternetAddress.tryParse(to) != null;
  if (to != null && !toAddress && !isLocalHost(to)) return false;
  if (origin == null) return true;
  final from = _hostOf(origin);
  return from != null && (isLocalHost(from) || (toAddress && from == to));
}

String? _hostOf(String? url) {
  final u = url == null ? null : Uri.tryParse(url);
  if (u == null || !(u.isScheme('http') || u.isScheme('https')) || u.host.isEmpty) return null;
  return u.host;
}

/// True when [req] may be answered; its response then names the page as allowed
/// (CORS). Otherwise it is answered with 403 and closed.
Future<bool> admit(HttpRequest req) async {
  final origin = req.headers.value('origin');
  if (!originAllowed(host: req.headers.value('host'), origin: origin)) {
    req.response.statusCode = HttpStatus.forbidden;
    await req.response.close();
    return false;
  }
  if (origin != null) {
    req.response.headers
      ..set('Access-Control-Allow-Origin', origin)
      ..set('Access-Control-Allow-Methods', 'GET, POST, PATCH, DELETE, OPTIONS')
      ..set('Access-Control-Allow-Headers', 'Content-Type, MCP-Protocol-Version')
      ..set('Access-Control-Max-Age', '600')
      ..set('Vary', 'Origin');
  }
  return true;
}
