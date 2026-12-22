import 'dart:async';

import 'package:flutter/foundation.dart';

/// Whether the overlays around the face (status bar, sensor toggles, settings
/// button, eye-mode chip, voice text) are shown. They hide after
/// [AppSettings.faceAutoHideSeconds] when [AppSettings.faceAutoHide] is on, and
/// come back on a touch ([poke]).
///
/// A view model of the face screen and the home pager only: nothing outside
/// the screen needs it, so it is not in AppState.
class ChromeViewModel extends ChangeNotifier {
  /// [autoHide] reads the two settings; [changes] says when they may have
  /// changed (AppState).
  ChromeViewModel({
    required Listenable changes,
    required (bool, int) Function() autoHide,
  }) : _changes = changes,
       _autoHide = autoHide {
    _last = _autoHide();
    _changes.addListener(_onChange);
    _refresh();
  }

  final Listenable _changes;
  final (bool, int) Function() _autoHide;
  late (bool, int) _last;
  Timer? _timer;

  bool _visible = true;
  bool get visible => _visible;

  /// A touch: show them, and start counting again.
  void poke() {
    _show();
    _schedule();
  }

  void _onChange() {
    final now = _autoHide();
    if (now == _last) return;
    _last = now;
    _refresh();
  }

  void _refresh() {
    if (_last.$1) {
      _schedule();
    } else {
      _timer?.cancel();
      _show();
    }
  }

  void _schedule() {
    _timer?.cancel();
    final (on, seconds) = _last;
    if (!on) return;
    _timer = Timer(Duration(seconds: seconds.clamp(1, 3600)), () {
      _visible = false;
      notifyListeners();
    });
  }

  void _show() {
    if (_visible) return;
    _visible = true;
    notifyListeners();
  }

  @override
  void dispose() {
    _timer?.cancel();
    _changes.removeListener(_onChange);
    super.dispose();
  }
}
