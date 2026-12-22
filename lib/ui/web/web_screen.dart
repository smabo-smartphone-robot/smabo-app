import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:webview_flutter/webview_flutter.dart';
import 'package:webview_flutter_android/webview_flutter_android.dart';
import 'package:webview_flutter_wkwebview/webview_flutter_wkwebview.dart';

import '../../core/i18n/i18n.dart';
import '../../core/models/app_settings.dart';

/// smabo-web inside the app, from this phone's own server. The app stays in
/// front (a browser would send it to the background, where the OS may stop
/// the server), so the server, the sensors and image processing keep running.
class WebScreen extends StatefulWidget {
  const WebScreen({super.key});

  static const url = 'http://127.0.0.1:${AppSettings.serverPort}/';

  /// Open smabo-web; when it closes, put back [orientations] (those of the
  /// screen it was opened from).
  static Future<void> open(BuildContext context, List<DeviceOrientation> orientations) async {
    await Navigator.of(context).push(MaterialPageRoute(builder: (_) => const WebScreen()));
    await SystemChrome.setPreferredOrientations(orientations);
  }

  @override
  State<WebScreen> createState() => _WebScreenState();
}

class _WebScreenState extends State<WebScreen> {
  late final WebViewController _web;
  bool _loading = true;
  bool _landscape = false;

  void _setOrientation() => SystemChrome.setPreferredOrientations(_landscape
      ? const [DeviceOrientation.landscapeLeft, DeviceOrientation.landscapeRight]
      : const [DeviceOrientation.portraitUp]);
  String? _error;

  @override
  void initState() {
    super.initState();
    // upright to start; the button in the bar turns it sideways and back.
    // The screen that opened it sets its own orientation back when this
    // closes (WebScreen.open)
    _setOrientation();

    // the camera preview (WebRTC, muted) should play without a tap
    final PlatformWebViewControllerCreationParams params =
        WebViewPlatform.instance is WebKitWebViewPlatform
            ? WebKitWebViewControllerCreationParams(
                allowsInlineMediaPlayback: true,
                mediaTypesRequiringUserAction: const <PlaybackMediaTypes>{},
              )
            : const PlatformWebViewControllerCreationParams();
    _web = WebViewController.fromPlatformCreationParams(params)
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setNavigationDelegate(NavigationDelegate(
        onPageStarted: (_) => setState(() {
          _loading = true;
          _error = null;
        }),
        onPageFinished: (_) => setState(() => _loading = false),
        onWebResourceError: (e) {
          if (e.isForMainFrame ?? true) {
            setState(() {
              _loading = false;
              _error = e.description;
            });
          }
        },
      ))
      ..loadRequest(Uri.parse(WebScreen.url));
    final android = _web.platform;
    if (android is AndroidWebViewController) {
      android.setMediaPlaybackRequiresUserGesture(false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      // back goes back inside smabo-web first, then closes it
      canPop: false,
      onPopInvokedWithResult: (didPop, _) async {
        if (didPop) return;
        if (await _web.canGoBack()) {
          await _web.goBack();
        } else if (context.mounted) {
          Navigator.of(context).pop();
        }
      },
      child: Scaffold(
        appBar: AppBar(
          toolbarHeight: 40,
          title: const Text('smabo-web', style: TextStyle(fontSize: 16)),
          leading: IconButton(
            icon: const Icon(Icons.close),
            tooltip: tr('Close'),
            onPressed: () => Navigator.of(context).pop(),
          ),
          actions: [
            IconButton(
              icon: Icon(_landscape ? Icons.stay_current_portrait : Icons.stay_current_landscape),
              tooltip: tr(_landscape ? 'Portrait' : 'Landscape'),
              onPressed: () {
                setState(() => _landscape = !_landscape);
                _setOrientation();
              },
            ),
            IconButton(
              icon: const Icon(Icons.refresh),
              tooltip: tr('Reload'),
              onPressed: () => _web.reload(),
            ),
          ],
        ),
        body: Stack(children: [
          WebViewWidget(controller: _web),
          if (_loading) const LinearProgressIndicator(minHeight: 2),
          if (_error != null)
            Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Text(
                  tr('Could not open smabo-web: {error}', {'error': _error}),
                  textAlign: TextAlign.center,
                ),
              ),
            ),
        ]),
      ),
    );
  }
}
