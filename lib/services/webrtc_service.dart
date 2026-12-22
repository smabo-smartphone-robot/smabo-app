import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

import '../core/models/app_settings.dart';

/// The phone camera over WebRTC. The phone is the camera peer itself; all
/// signalling rides the server (packages/smabo_server) as small JSON messages.
///
///  - **smabo-web preview** (one connection per browser tab, keyed by its
///    `peer` id): web → `/webrtc/preview {on, peer}`; the app offers on
///    `/webrtc/preview/offer {sdp, type, peer}` with its ICE candidates inside the
///    SDP (it waits for gathering); web answers on `/webrtc/preview/answer` and trickles
///    `/webrtc/preview/ice_candidate`.
///  - **an extension** (a program outside the phone, e.g. smabo-ros's
///    webrtc_camera_node → /camera/image_raw), only while one reads `/webrtc/offer`
///    and "video" is chosen to be sent outside: the app offers on `/webrtc/offer`, trickles
///    `/webrtc/ice_candidate`, and applies `/webrtc/answer`.
///
/// [captureFrame] gives the app's own image processing a still (PNG).
class WebRtcService {
  WebRtcService(this._publish, {this.onChange});

  final void Function(String topic, Map<String, dynamic> msg) _publish;

  /// Called when a video connection comes up or goes down.
  final void Function()? onChange;

  /// The peer connections whose video link is up (state connected).
  final Set<RTCPeerConnection> _up = {};

  /// Whether the video reaches a browser (smabo-web) now.
  bool get webVideoConnected => webVideoCount > 0;

  /// How many browsers get the video now.
  int get webVideoCount => _webPcs.values.where(_up.contains).length;

  /// Whether the video reaches the extension (e.g. smabo-ros) now.
  bool get extVideoConnected => _extPc != null && _up.contains(_extPc);

  MediaStream? _stream;
  RTCPeerConnection? _extPc;
  final Map<String, RTCPeerConnection> _webPcs = {};
  String? _reader;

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
    if (_reader != null) await _offerToExtension();
  }

  /// Who outside gets the video ([RosProtocol.readerOf] `/webrtc/offer`), or null: nobody,
  /// or it is not chosen. A new one gets a new offer.
  Future<void> setVideoReader(String? reader) async {
    if (reader == _reader) return;
    _reader = reader;
    if (reader != null) {
      if (_stream != null) await _offerToExtension();
    } else {
      await _close(_extPc);
      _extPc = null;
    }
  }

  // ── extension ─────────────────────────────────────────────────────────────
  Future<void> _offerToExtension() async {
    final stream = _stream;
    if (stream == null) return;
    await _close(_extPc);
    final pc = await _newPc(stream);
    _extPc = pc;
    pc.onIceCandidate = (c) {
      if (c.candidate == null) return;
      _publish('/webrtc/ice_candidate', {
        'candidate': c.candidate,
        'sdp_mid': c.sdpMid ?? '',
        'sdp_mline_index': c.sdpMLineIndex ?? 0,
      });
    };
    final offer = await pc.createOffer({});
    await pc.setLocalDescription(offer);
    _publish('/webrtc/offer', {'type': offer.type, 'sdp': offer.sdp});
    debugPrint('WebRTC: offer sent to the extension');
  }

  Future<void> handleAnswer(Map<String, dynamic> d) async {
    final pc = _extPc;
    if (pc == null) return;
    try {
      await pc.setRemoteDescription(RTCSessionDescription(d['sdp'] as String, d['type'] as String));
    } catch (e) {
      debugPrint('WebRTC: extension answer failed — $e');
    }
  }

  // ── smabo-web preview ─────────────────────────────────────────────────────
  Future<void> handlePreview(Map<String, dynamic> d) async {
    final peer = d['peer'];
    if (peer is! String) return;
    await _close(_webPcs.remove(peer));
    if (d['enabled'] != true) return;
    final stream = _stream;
    if (stream == null) return; // camera off: nothing to show (web asks again later)
    late final RTCPeerConnection pc;
    pc = await _newPc(stream, onState: (s) {
      if ((s == RTCPeerConnectionState.RTCPeerConnectionStateFailed ||
              s == RTCPeerConnectionState.RTCPeerConnectionStateClosed) &&
          identical(_webPcs[peer], pc)) {
        _webPcs.remove(peer);
        _close(pc);
      }
    });
    _webPcs[peer] = pc;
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
    _publish('/webrtc/preview/offer', {'type': local.type, 'sdp': local.sdp, 'peer': peer});
  }

  Future<void> handleWebAnswer(Map<String, dynamic> d) async {
    final pc = _webPcs[d['peer']];
    if (pc == null) return;
    try {
      await pc.setRemoteDescription(RTCSessionDescription(d['sdp'] as String, d['type'] as String));
    } catch (e) {
      debugPrint('WebRTC: web answer failed — $e');
    }
  }

  Future<void> handleWebIce(Map<String, dynamic> d) async {
    final pc = _webPcs[d['peer']];
    if (pc == null || d['candidate'] is! String) return;
    try {
      await pc.addCandidate(RTCIceCandidate(d['candidate'] as String, d['sdp_mid'] as String?,
          (d['sdp_mline_index'] as num?)?.toInt()));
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
  /// A peer connection sending [stream]; whether its link is up is kept in
  /// [_up] (then [onState], if given).
  Future<RTCPeerConnection> _newPc(MediaStream stream,
      {void Function(RTCPeerConnectionState)? onState}) async {
    final pc = await createPeerConnection({
      'iceServers': [], // same Wi-Fi: no STUN/TURN needed
      'sdpSemantics': 'unified-plan',
    });
    pc.onConnectionState = (s) {
      final up = s == RTCPeerConnectionState.RTCPeerConnectionStateConnected;
      if (up ? _up.add(pc) : _up.remove(pc)) onChange?.call();
      onState?.call(s);
    };
    for (final track in stream.getVideoTracks()) {
      await pc.addTrack(track, stream);
    }
    return pc;
  }

  Future<void> _close(RTCPeerConnection? pc) async {
    if (pc == null) return;
    if (_up.remove(pc)) onChange?.call();
    await pc.close();
  }

  Future<void> stop() async {
    await _close(_extPc);
    _extPc = null;
    for (final pc in _webPcs.values) {
      await _close(pc);
    }
    _webPcs.clear();
    _stream?.getTracks().forEach((t) => t.stop());
    await _stream?.dispose();
    _stream = null;
  }

  Future<void> dispose() => stop();
}
