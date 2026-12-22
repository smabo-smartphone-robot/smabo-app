package com.smabo.smabo

import android.content.Context
import android.net.wifi.WifiManager
import android.os.Bundle
import android.view.WindowManager
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    // Android drops incoming multicast unless an app holds this lock. The server's
    // mDNS responder (smabo-app.local) needs it to hear queries.
    private var multicastLock: WifiManager.MulticastLock? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        // The phone is the robot's face and its server (:9090): if the screen
        // went off, the phone would sleep and smabo-mcu and browsers would lose
        // it. Keep the screen on while this app is in front (the flag only
        // applies while the window is visible; leaving the app lets it sleep).
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        val wifi = applicationContext.getSystemService(Context.WIFI_SERVICE) as WifiManager
        multicastLock = wifi.createMulticastLock("smabo-mdns").apply {
            setReferenceCounted(false)
            acquire()
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        // speech recognition of an utterance already recorded (AudioRecognizer)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "smabo/audio_stt")
            .setMethodCallHandler(AudioRecognizer(applicationContext))
    }

    override fun onDestroy() {
        multicastLock?.release()
        multicastLock = null
        super.onDestroy()
    }
}
