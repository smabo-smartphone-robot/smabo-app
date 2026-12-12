import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

import '../core/models/app_settings.dart';

/// The phone camera over WebRTC. The phone is the camera peer itself; all
/// signalling rides the hub (packages/smabo_hub) as small JSON messages.
///
///  - **smabo-web preview** (one connection per browser tab, keyed by its
///    `peer` id): web → `/webrtc/preview {on, peer}`; the app offers on
///    `/webrtc/web_offer {sdp, type, peer}` with its ICE candidates inside the
///    SDP (it waits for gathering, as the earlier Python server's aiortc did, so smabo-web
///    needs no change); web answers on `/webrtc/web_answer` and trickles
///    `/webrtc/web_ice`.
///  - **an extension** (a program outside the phone, e.g. smabo-ros's
///    webrtc_camera_node → /camera/image_raw), only while one is connected
///    and "video" is chosen to be sent outside: the app offers on `/webrtc/offer`, trickles
///    `/webrtc/app_ice`, and applies `/webrtc/answer`.
///
/// [captureFrame] gives the app's own image processing a still (PNG).
class WebRtcService {
  WebRtcService(this._publish);

  final void Function(String topic, Map<String, dynamic> msg) _publish;

  MediaStream? _stream;
  RTCPeerConnection? _extPc;
  final Map<String, RTCPeerConnection> _webPcs = {};
  bool _extConnected = false;

  bool get isActive => _stream != null;

  /// Open the camera (the "camera" switch).
  Future<void> start(AppSettings settings) async {
    await stop();
    try {
      _stream = await navigator.mediaDevices.getUserMedia({
        'video': {
          'facingMode': settings.cameraFront ? 'user' : 'environment',
          'width': {'ideal': 640},
          'height': {'ideal': 480},
        },
        'audio': false,
      });
    } catch (e) {
      debugPrint('WebRTC: camera failed — $e');
      return;
    }
    if (_extConnected) await _offerToExtension();
  }

  /// Whether the video goes to an extension (a program outside the phone):
  /// one is connected (`/server/info` `ext`) and the video is chosen.
  Future<void> setExtensionConnected(bool on) async {
    if (on == _extConnected) return;
    _extConnected = on;
    if (on) {
      if (_stream != null) await _offerToExtension();
    } else {
      await _extPc?.close();
      _extPc = null;
    }
  }

  // ── extension ─────────────────────────────────────────────────────────────
  Future<void> _offerToExtension() async {
    final stream = _stream;
    if (stream == null) return;
    await _extPc?.close();
    final pc = await _newPc(stream);
    _extPc = pc;
    pc.onIceCandidate = (c) {
      if (c.candidate == null) return;
      _publish('/webrtc/app_ice', {
        'data': jsonEncode({'candidate': c.candidate, 'sdpMid': c.sdpMid, 'sdpMLineIndex': c.sdpMLineIndex}),
      });
    };
    final offer = await pc.createOffer({});
    await pc.setLocalDescription(offer);
    _publish('/webrtc/offer', {'data': jsonEncode({'sdp': offer.sdp, 'type': offer.type})});
    debugPrint('WebRTC: offer sent to the extension');
  }

  Future<void> handleAnswer(Map<String, dynamic> msg) async {
    final d = _data(msg);
    final pc = _extPc;
    if (d == null || pc == null) return;
    try {
      await pc.setRemoteDescription(RTCSessionDescription(d['sdp'] as String, d['type'] as String));
    } catch (e) {
      debugPrint('WebRTC: extension answer failed — $e');
    }
  }

  // ── smabo-web preview ─────────────────────────────────────────────────────
  Future<void> handlePreview(Map<String, dynamic> msg) async {
    final d = _data(msg);
    final peer = d?['peer'];
    if (d == null || peer is! String) return;
    await _webPcs.remove(peer)?.close();
    if (d['on'] != true) return;
    final stream = _stream;
    if (stream == null) return; // camera off: nothing to show (web asks again later)
    final pc = await _newPc(stream);
    _webPcs[peer] = pc;
    pc.onConnectionState = (s) {
      if ((s == RTCPeerConnectionState.RTCPeerConnectionStateFailed ||
              s == RTCPeerConnectionState.RTCPeerConnectionStateClosed) &&
          identical(_webPcs[peer], pc)) {
        _webPcs.remove(peer);
        pc.close();
      }
    };
    final gathered = Completer<void>();
    pc.onIceGatheringState = (s) {
      if (s == RTCIceGatheringState.RTCIceGatheringStateComplete && !gathered.isCompleted) gathered.complete();
    };
    final offer = await pc.createOffer({});
    await pc.setLocalDescription(offer);
    // smabo-web takes the candidates from the offer (no trickle from our side)
    await gathered.future.timeout(const Duration(seconds: 3), onTimeout: () {});
    if (!identical(_webPcs[peer], pc)) return; // superseded
    final local = await pc.getLocalDescription() ?? offer;
    _publish('/webrtc/web_offer', {'data': jsonEncode({'sdp': local.sdp, 'type': local.type, 'peer': peer})});
  }

  Future<void> handleWebAnswer(Map<String, dynamic> msg) async {
    final d = _data(msg);
    final pc = _webPcs[d?['peer']];
    if (d == null || pc == null) return;
    try {
      await pc.setRemoteDescription(RTCSessionDescription(d['sdp'] as String, d['type'] as String));
    } catch (e) {
      debugPrint('WebRTC: web answer failed — $e');
    }
  }

  Future<void> handleWebIce(Map<String, dynamic> msg) async {
    final d = _data(msg);
    final pc = _webPcs[d?['peer']];
    if (d == null || pc == null || d['candidate'] is! String) return;
    try {
      await pc.addCandidate(RTCIceCandidate(d['candidate'] as String, d['sdpMid'] as String?,
          (d['sdpMLineIndex'] as num?)?.toInt()));
    } catch (e) {
      debugPrint('WebRTC: web ICE failed — $e');
    }
  }

  // ── frames for the app's own image processing ─────────────────────────────
  /// One still of the camera as PNG, or null when the camera is off.
  Future<Uint8List?> captureFrame() async {
    final tracks = _stream?.getVideoTracks() ?? const [];
    if (tracks.isEmpty) return null;
    try {
      return (await tracks.first.captureFrame()).asUint8List();
    } catch (e) {
      debugPrint('WebRTC: captureFrame failed — $e');
      return null;
    }
  }

  // ── helpers ───────────────────────────────────────────────────────────────
  Future<RTCPeerConnection> _newPc(MediaStream stream) async {
    final pc = await createPeerConnection({
      'iceServers': [], // same Wi-Fi: no STUN/TURN needed
      'sdpSemantics': 'unified-plan',
    });
    for (final track in stream.getVideoTracks()) {
      await pc.addTrack(track, stream);
    }
    return pc;
  }

  static Map<String, dynamic>? _data(Map<String, dynamic> msg) {
    try {
      final d = jsonDecode(msg['data'] as String);
      return d is Map<String, dynamic> ? d : null;
    } catch (_) {
      return null;
    }
  }

  Future<void> stop() async {
    await _extPc?.close();
    _extPc = null;
    for (final pc in _webPcs.values) {
      await pc.close();
    }
    _webPcs.clear();
    _stream?.getTracks().forEach((t) => t.stop());
    await _stream?.dispose();
    _stream = null;
  }

  Future<void> dispose() => stop();
}
