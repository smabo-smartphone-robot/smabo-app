import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:provider/provider.dart';

import 'core/i18n/i18n.dart';
import 'state/app_state.dart';
import 'ui/chrome_view_model.dart';
import 'ui/face/face_render.dart';
import 'ui/home_pager.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // The robot wears the phone like a face — lock to landscape and stay awake.
  await SystemChrome.setPreferredOrientations([
    DeviceOrientation.landscapeLeft,
    DeviceOrientation.landscapeRight,
  ]);
  await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);

  final state = AppState(renderFace: renderFacePng);
  await state.init();

  runApp(
    MultiProvider(
      providers: [
        ChangeNotifierProvider<AppState>.value(value: state),
        ChangeNotifierProvider<ChromeViewModel>(
          create: (_) => ChromeViewModel(
            changes: state,
            autoHide: () => (
              state.settings.faceAutoHide,
              state.settings.faceAutoHideSeconds,
            ),
          ),
        ),
      ],
      child: const SmaboApp(),
    ),
  );
}

class SmaboApp extends StatelessWidget {
  const SmaboApp({super.key});

  @override
  Widget build(BuildContext context) {
    // The UI language: tr() reads I18n, so a change rebuilds every widget.
    final setting = context.select<AppState, String>((s) => s.settings.language);
    final before = I18n.lang;
    I18n.apply(setting);
    if (I18n.lang != before) {
      WidgetsBinding.instance.addPostFrameCallback(
          (_) => WidgetsBinding.instance.reassembleApplication());
    }
    return MaterialApp(
      title: 'smabo',
      locale: Locale(I18n.lang),
      supportedLocales: const [Locale('en'), Locale('ja')],
      localizationsDelegates: GlobalMaterialLocalizations.delegates,
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        brightness: Brightness.dark,
        scaffoldBackgroundColor: Colors.black,
        colorScheme: const ColorScheme.dark(
          primary: Color(0xFF4FC3F7),
          secondary: Color(0xFF80DEEA),
        ),
        useMaterial3: true,
      ),
      home: const HomePager(),
    );
  }
}
