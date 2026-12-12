import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../../core/models/app_settings.dart';
import '../../state/app_state.dart';
import 'hub_tile.dart';
import 'sensor_preview.dart';
import '../../core/i18n/i18n.dart';

/// Settings: server connection endpoint, sensor/voice options and face UI.
class SettingsScreen extends StatefulWidget {
  const SettingsScreen({super.key});

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  late AppSettings _draft;
  late final AppState _appState;
  late final TextEditingController _wakeWord;

  static const _ttsLanguages = [
    'en-US', 'en-GB', 'ja-JP', 'ko-KR', 'zh-CN', 'fr-FR', 'de-DE', 'es-ES',
  ];
  static const _sttLocales = [
    'en_US', 'en_GB', 'ja_JP', 'ko_KR', 'zh_CN', 'fr_FR', 'de_DE', 'es_ES',
  ];

  @override
  void initState() {
    super.initState();
    SystemChrome.setPreferredOrientations([
      DeviceOrientation.portraitUp,
      DeviceOrientation.portraitDown,
    ]);
    _appState = context.read<AppState>();
    _draft = _appState.settings.copy();
    _wakeWord = TextEditingController(text: _draft.wakeWord);
  }

  @override
  void dispose() {
    SystemChrome.setPreferredOrientations([
      DeviceOrientation.landscapeLeft,
      DeviceOrientation.landscapeRight,
    ]);
    // Persist pending edits that don't need a reconnect when leaving the screen,
    // so they stick even without pressing "Save & reconnect". (TTS language /
    // recognition locale already apply live on selection; this is the backstop
    // for the wake word and the IMU rate number field.)
    _appState.setWakeWord(_wakeWord.text.trim());
    _appState.setImuRate(_draft.imuRateHz);
    _wakeWord.dispose();
    super.dispose();
  }

  Future<void> _saveAppSettings() async {
    _draft.wakeWord = _wakeWord.text.trim();
    await context.read<AppState>().updateSettings(_draft);
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(tr('Settings saved'))),
      );
    }
  }

  void _applyFaceSettings() {
    final s = context.read<AppState>().settings.copy()
      ..faceAutoHide = _draft.faceAutoHide
      ..faceAutoHideSeconds = _draft.faceAutoHideSeconds;
    context.read<AppState>().updateSettings(s);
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
          _section('Language'),
          _languageSelector(),

          const SizedBox(height: 24),
          _section('Connections'),
          HubTile(state: state),

          const SizedBox(height: 24),
          _section('Camera'),
          _lensSelector(state),
          _sendOutside(state, [
            (tr('Image processing results (/vision/*)'), 'results', _draft.sendResults),
            (tr('Video (WebRTC)'), 'video', _draft.sendVideo),
          ]),

          const SizedBox(height: 24),
          _section('Odometry'),
          SwitchListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            title: Text(tr('Compute odometry')),
            subtitle: Text(tr(
                'Work out the position and heading (/odom) from the ESP32\'s '
                'wheel speeds. Off: smabo-web shows no odometry; a program '
                'outside can compute it from the wheel speeds instead.')),
            value: _draft.odomEnabled,
            onChanged: (v) {
              setState(() => _draft.odomEnabled = v);
              state.setOdomEnabled(v);
            },
          ),
          _sendOutside(state, [
            (tr('Odometry (/odom)'), 'odom', _draft.sendOdom),
            (tr('Wheel speeds (/wheel_vel)'), 'wheel_vel', _draft.sendWheelVel),
          ]),

          const SizedBox(height: 24),
          _section('IMU'),
          _intField('Publish rate (Hz)', _draft.imuRateHz,
              (v) => _draft.imuRateHz = v),

          const SizedBox(height: 24),
          _section('Sensor preview'),
          SensorPreview(state: state),

          const SizedBox(height: 24),
          _section('Voice'),
          _textField('Wake word', _wakeWord),
          ElevatedButton.icon(
            icon: const Icon(Icons.save),
            label: Text(tr('Save')),
            onPressed: _saveAppSettings,
          ),
          const SizedBox(height: 8),
          _speechOutside(state),
          _langDropdown(
            'Speech (TTS) language',
            _ttsLanguages,
            _draft.ttsLanguage,
            (v) {
              setState(() => _draft.ttsLanguage = v);
              context.read<AppState>().setTtsLanguage(v);
            },
          ),
          _langDropdown(
            'Recognition locale',
            _sttLocales,
            _draft.sttLocaleId,
            (v) {
              setState(() => _draft.sttLocaleId = v);
              context.read<AppState>().setSttLocale(v);
            },
          ),
          SwitchListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            title: Text(tr('Read aloud received text (TTS)')),
            subtitle: Text(tr(
                'Speak text received on /speech/say. Also toggleable from the '
                'face screen.')),
            value: _draft.ttsEnabled,
            onChanged: (v) {
              setState(() => _draft.ttsEnabled = v);
              context.read<AppState>().toggleTts(v);
            },
          ),
          SwitchListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            title: Text(tr('Show received text as a speech bubble')),
            subtitle: Text(tr(
                'Display text received on /speech/say over the face. Also '
                'toggleable from the face screen.')),
            value: _draft.speechBubbleEnabled,
            onChanged: (v) {
              setState(() => _draft.speechBubbleEnabled = v);
              context.read<AppState>().toggleSpeechBubble(v);
            },
          ),
          SwitchListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            title: Text(tr('Ignore repeated text')),
            subtitle: Text(tr(
                'Skip a /speech/say message identical to the previous one '
                '(e.g. vision repeating the same AR/QR text every frame).')),
            value: _draft.ignoreRepeatedSpeech,
            onChanged: (v) {
              setState(() => _draft.ignoreRepeatedSpeech = v);
              context.read<AppState>().toggleIgnoreRepeatedSpeech(v);
            },
          ),

          const SizedBox(height: 24),
          _section('Overlay UI'),
          SwitchListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            title: Text(tr('Auto-hide overlay UI')),
            subtitle: Text(tr(
                'Hide the status / sensor / settings buttons after a delay. '
                'Double-tap the screen to show them again.')),
            value: _draft.faceAutoHide,
            onChanged: (v) {
              setState(() => _draft.faceAutoHide = v);
              _applyFaceSettings();
            },
          ),
          if (_draft.faceAutoHide)
            _intField('Hide after (seconds)', _draft.faceAutoHideSeconds, (v) {
              _draft.faceAutoHideSeconds = v;
              _applyFaceSettings();
            }),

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
    'Language',
    'Connections',
    'Camera',
    'Odometry',
    'IMU',
    'Sensor preview',
    'Voice',
    'Overlay UI',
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

  /// What is sent outside the phone: any combination of [items]
  /// (label, what for AppState.setSendOutside, on).
  Widget _sendOutside(AppState state, List<(String, String, bool)> items) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(tr('Send outside'), style: const TextStyle(color: Colors.white54)),
          for (final (label, what, on) in items)
            CheckboxListTile(
              dense: true,
              contentPadding: EdgeInsets.zero,
              controlAffinity: ListTileControlAffinity.leading,
              title: Text(label),
              value: on,
              onChanged: (v) {
                setState(() {
                  switch (what) {
                    case 'text':
                      _draft.sendText = v!;
                    case 'audio':
                      _draft.sendAudio = v!;
                    case 'results':
                      _draft.sendResults = v!;
                    case 'video':
                      _draft.sendVideo = v!;
                    case 'odom':
                      _draft.sendOdom = v!;
                    case 'wheel_vel':
                      _draft.sendWheelVel = v!;
                  }
                });
                state.setSendOutside(what, v!);
              },
            ),
          Text(
              tr('Sent only while a program outside the phone (such as one on a PC) is connected.') +
                  (state.extensionConnected ? '' : tr(' (nothing outside is connected now)')),
              style: Theme.of(context).textTheme.bodySmall),
        ],
      ),
    );
  }

  /// Speech sent outside: the text, the audio, or nothing (one at a time:
  /// recognising and recording cannot share the mic).
  Widget _speechOutside(AppState state) {
    final cur = _draft.sendAudio ? 'audio' : _draft.sendText ? 'text' : 'none';
    void pick(String? v) {
      if (v == null) return;
      setState(() {
        _draft.sendText = v == 'text';
        _draft.sendAudio = v == 'audio';
      });
      state.setSendOutside('text', v == 'text');
      state.setSendOutside('audio', v == 'audio');
    }

    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(tr('Send outside'), style: const TextStyle(color: Colors.white54)),
          RadioGroup<String>(
            groupValue: cur,
            onChanged: pick,
            child: Column(children: [
              for (final (v, label) in [
                ('text', tr('Text recognised on this phone (/speech/recognized)')),
                ('audio', tr('Audio (/speech/audio), not recognised on this phone')),
                ('none', tr('Nothing')),
              ])
                RadioListTile<String>(dense: true, contentPadding: EdgeInsets.zero, value: v, title: Text(label)),
            ]),
          ),
          Text(
              tr('Sent only while a program outside the phone (such as one on a PC) is connected.') +
                  (state.extensionConnected ? '' : tr(' (nothing outside is connected now)')),
              style: Theme.of(context).textTheme.bodySmall),
        ],
      ),
    );
  }

  Widget _textField(String label, TextEditingController c) => Padding(
        padding: const EdgeInsets.only(bottom: 12),
        child: TextField(
          controller: c,
          decoration: InputDecoration(labelText: tr(label)),
        ),
      );

  Widget _langDropdown(
    String label,
    List<String> options,
    String current,
    ValueChanged<String> onChanged,
  ) {
    final items = [
      ...options,
      if (!options.contains(current)) current,
    ];
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Row(
        children: [
          Expanded(
            child: Text(tr(label), style: const TextStyle(color: Colors.white54)),
          ),
          DropdownButton<String>(
            value: current,
            dropdownColor: const Color(0xFF111111),
            items: [
              for (final o in items)
                DropdownMenuItem(value: o, child: Text(o)),
            ],
            onChanged: (v) {
              if (v != null) onChanged(v);
            },
          ),
        ],
      ),
    );
  }

  Widget _lensSelector(AppState state) {
    final front = _draft.cameraFront;
    void set(bool f) {
      setState(() => _draft.cameraFront = f);
      state.setCameraFront(f);
    }

    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Row(
        children: [
          Text(tr('Lens: '), style: const TextStyle(color: Colors.white54)),
          const SizedBox(width: 8),
          ChoiceChip(
            label: Text(tr('Front')),
            selected: front,
            onSelected: (_) => set(true),
          ),
          const SizedBox(width: 8),
          ChoiceChip(
            label: Text(tr('Back')),
            selected: !front,
            onSelected: (_) => set(false),
          ),
        ],
      ),
    );
  }

  Widget _intField(String label, int value, void Function(int) onChanged) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: TextField(
        controller: TextEditingController(text: '$value'),
        keyboardType: TextInputType.number,
        decoration: InputDecoration(labelText: tr(label)),
        onChanged: (s) {
          final v = int.tryParse(s);
          if (v != null) onChanged(v);
        },
      ),
    );
  }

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
