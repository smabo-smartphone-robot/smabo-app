import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../../core/models/app_settings.dart';
import '../../state/app_state.dart';
import 'connection_status.dart';
import 'server_tile.dart';
import '../web/web_screen.dart';
import '../../core/i18n/i18n.dart';

/// Settings: the connection, the language and the log. Everything else is set
/// in smabo-web (opened from here, inside the app).
class SettingsScreen extends StatefulWidget {
  const SettingsScreen({super.key});

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  late AppSettings _draft;
  late final AppState _appState;

  @override
  void initState() {
    super.initState();
    SystemChrome.setPreferredOrientations([
      DeviceOrientation.portraitUp,
      DeviceOrientation.portraitDown,
    ]);
    _appState = context.read<AppState>();
    _draft = _appState.settings.copy();
  }

  @override
  void dispose() {
    SystemChrome.setPreferredOrientations([
      DeviceOrientation.landscapeLeft,
      DeviceOrientation.landscapeRight,
    ]);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final state = context.watch<AppState>();
    return Scaffold(
      appBar: AppBar(title: Text(tr('Settings'))),
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
          _toc(),
          // what is connected now, then where to connect
          _section('Connection status'),
          ConnectionStatus(state: state),

          const SizedBox(height: 24),
          _section('Connections'),
          ServerTile(state: state),

          // everything else (sensors, image processing, odometry, voice, the
          // buttons on the face) is set in smabo-web: one place for settings
          const SizedBox(height: 24),
          _section('Other settings'),
          Text(tr('Sensors, image processing, odometry, voice and other settings are changed in smabo-web.'),
              style: const TextStyle(color: Colors.white70)),
          const SizedBox(height: 8),
          ElevatedButton(
            onPressed: () => WebScreen.open(context, const [
              DeviceOrientation.portraitUp,
              DeviceOrientation.portraitDown,
            ]),
            child: Text(tr('Open smabo-web')),
          ),

          const SizedBox(height: 24),
          _section('Language'),
          _languageSelector(),

          const SizedBox(height: 24),
          _section('Log'),
          _logView(state),
          ],
        ),
      ),
    );
  }

  // ---- table of contents ----
  static const _sectionTitles = [
    'Connection status',
    'Connections',
    'Other settings',
    'Language',
    'Log',
  ];
  final Map<String, GlobalKey> _sectionKeys = {
    for (final t in _sectionTitles) t: GlobalKey(),
  };

  void _jumpTo(String title) {
    final ctx = _sectionKeys[title]?.currentContext;
    if (ctx != null) {
      Scrollable.ensureVisible(
        ctx,
        duration: const Duration(milliseconds: 350),
        curve: Curves.easeInOut,
        alignment: 0.0,
      );
    }
  }

  Widget _toc() {
    return Container(
      margin: const EdgeInsets.only(bottom: 16),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: Colors.white10,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(tr('Contents'),
              style: TextStyle(
                  color: Colors.white54, fontWeight: FontWeight.bold)),
          const SizedBox(height: 8),
          Wrap(
            spacing: 16,
            runSpacing: 10,
            children: [
              for (final t in _sectionTitles)
                InkWell(
                  onTap: () => _jumpTo(t),
                  child: Text(tr(t),
                      style: const TextStyle(
                          color: Colors.cyanAccent,
                          decoration: TextDecoration.underline)),
                ),
            ],
          ),
        ],
      ),
    );
  }

  /// Auto / English / 日本語: applied at once (not with "Save").
  Widget _languageSelector() {
    const names = {'auto': 'Auto', 'en': 'English', 'ja': '日本語'};
    return Wrap(spacing: 8, children: [
      for (final v in I18n.settings)
        ChoiceChip(
          label: Text(v == 'auto' ? tr('Auto (phone language)') : names[v]!),
          selected: _draft.language == v,
          onSelected: (_) {
            setState(() => _draft.language = v);
            final s = context.read<AppState>().settings.copy()..language = v;
            context.read<AppState>().updateSettings(s);
          },
        ),
    ]);
  }

  Widget _section(String t) => Padding(
        key: _sectionKeys[t],
        padding: const EdgeInsets.only(bottom: 8),
        child: Text(tr(t),
            style: const TextStyle(
                color: Colors.cyanAccent,
                fontSize: 16,
                fontWeight: FontWeight.bold)),
      );

  /// (label, what for AppState.setSendOutside, on). An item in [disabled]
  /// cannot be changed now; its value says why.
  /// recognising and recording cannot share the mic).
  Widget _logView(AppState state) {
    return Container(
      height: 160,
      padding: const EdgeInsets.all(8),
      decoration: BoxDecoration(
        color: Colors.white10,
        borderRadius: BorderRadius.circular(8),
      ),
      child: ListView(
        children: state.log
            .map((l) => Text(l,
                style: const TextStyle(
                    fontFamily: 'monospace',
                    fontSize: 11,
                    color: Colors.white70)))
            .toList(),
      ),
    );
  }
}
