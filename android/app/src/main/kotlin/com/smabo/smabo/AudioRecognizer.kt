package com.smabo.smabo

import android.content.Context
import android.content.Intent
import android.media.AudioFormat
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.ParcelFileDescriptor
import android.speech.RecognitionListener
import android.speech.RecognizerIntent
import android.speech.SpeechRecognizer
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * Recognise speech from audio this app has already recorded (16-bit mono PCM),
 * so the same utterance can be sent as audio (/speech/audio) and as text
 * (/speech/recognized). The platform recogniser reads the PCM from a pipe
 * (RecognizerIntent.EXTRA_AUDIO_SOURCE, Android 13+) instead of the mic.
 *
 * Channel "smabo/audio_stt", method "recognize":
 *   {pcm: ByteArray, rate: Int, locale: String} → {text: String?, error: Int?}
 * method "available" → Boolean
 */
class AudioRecognizer(private val context: Context) : MethodChannel.MethodCallHandler {
    private val main = Handler(Looper.getMainLooper())

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        if (call.method == "available") return result.success(Build.VERSION.SDK_INT >= 33)
        if (call.method != "recognize") return result.notImplemented()
        if (Build.VERSION.SDK_INT < 33) {
            return result.success(mapOf("text" to null, "error" to -1)) // needs Android 13+
        }
        val pcm = call.argument<ByteArray>("pcm") ?: ByteArray(0)
        val rate = call.argument<Int>("rate") ?: 16000
        val locale = call.argument<String>("locale") ?: "ja-JP"
        main.post { recognize(pcm, rate, locale, result) }
    }

    private fun recognize(pcm: ByteArray, rate: Int, locale: String, result: MethodChannel.Result) {
        val sr = SpeechRecognizer.createSpeechRecognizer(context)
        val pipe = ParcelFileDescriptor.createPipe()
        var done = false
        // fed from a pipe, the recogniser gives the text in its partial
        // results and an empty final one (seen on a Galaxy S25)
        var lastPartial: String? = null
        fun finish(text: String?, error: Int?) {
            if (done) return
            done = true
            try { pipe[0].close() } catch (_: Exception) {}
            sr.destroy()
            result.success(mapOf("text" to text, "error" to error))
        }
        sr.setRecognitionListener(object : RecognitionListener {
            override fun onResults(b: Bundle?) {
                val text = b?.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION)?.firstOrNull()
                finish(if (text.isNullOrEmpty()) lastPartial else text, null)
            }
            override fun onError(e: Int) = finish(lastPartial, if (lastPartial == null) e else null)
            override fun onReadyForSpeech(p: Bundle?) {}
            override fun onBeginningOfSpeech() {}
            override fun onRmsChanged(v: Float) {}
            override fun onBufferReceived(b: ByteArray?) {}
            override fun onEndOfSpeech() {}
            override fun onPartialResults(b: Bundle?) {
                val p = b?.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION)?.firstOrNull()
                if (!p.isNullOrEmpty()) lastPartial = p
            }
            override fun onEvent(t: Int, b: Bundle?) {}
        })
        val intent = Intent(RecognizerIntent.ACTION_RECOGNIZE_SPEECH).apply {
            putExtra(RecognizerIntent.EXTRA_LANGUAGE_MODEL, RecognizerIntent.LANGUAGE_MODEL_FREE_FORM)
            putExtra(RecognizerIntent.EXTRA_LANGUAGE, locale)
            putExtra(RecognizerIntent.EXTRA_PARTIAL_RESULTS, true)
            putExtra(RecognizerIntent.EXTRA_AUDIO_SOURCE, pipe[0])
            putExtra(RecognizerIntent.EXTRA_AUDIO_SOURCE_CHANNEL_COUNT, 1)
            putExtra(RecognizerIntent.EXTRA_AUDIO_SOURCE_ENCODING, AudioFormat.ENCODING_PCM_16BIT)
            putExtra(RecognizerIntent.EXTRA_AUDIO_SOURCE_SAMPLING_RATE, rate)
        }
        sr.startListening(intent)
        // feed the recording, then end of stream (closing the write end)
        Thread {
            ParcelFileDescriptor.AutoCloseOutputStream(pipe[1]).use { it.write(pcm) }
        }.start()
        main.postDelayed({ finish(lastPartial, if (lastPartial == null) -2 else null) }, 15000) // no answer in 15 s
    }
}
