package dev.camillobucciarelli.kdbxKeyVault

import android.content.Intent
import android.os.Build
import dev.camillobucciarelli.kdbxKeyVault.autofill.AndroidAutofillV2Channel
import dev.camillobucciarelli.kdbxKeyVault.autofill.EXTRA_CAPTURE_TOKEN
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.Executors

class MainActivity : FlutterFragmentActivity() {
    private var channelHandler: AndroidAutofillV2Channel? = null
    private var methodChannel: MethodChannel? = null
    private var onDropboxCallback: (() -> Unit)? = null
    private val qrDecodeExecutor = Executors.newSingleThreadExecutor()

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val handler = AndroidAutofillV2Channel(applicationContext)
        val channel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            AndroidAutofillV2Channel.CHANNEL_NAME,
        )
        channel.setMethodCallHandler(handler::handle)
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "dev.camillobucciarelli.kdbxKeyVault/install_source",
        ).setMethodCallHandler { call, result ->
            if (call.method == "installerPackage") result.success(installerPackage())
            else result.notImplemented()
        }
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "dev.camillobucciarelli.kdbxKeyVault/qr_decoder",
        ).setMethodCallHandler(::handleQrDecode)
        val dropboxChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "dev.camillobucciarelli.kdbxKeyVault/dropbox_sign_in",
        )
        dropboxChannel.setMethodCallHandler { call, result ->
            if (call.method == "takePendingUrls") result.success(DropboxCallbacks.takeAll())
            else result.notImplemented()
        }
        onDropboxCallback = { dropboxChannel.invokeMethod("callbackReceived", null) }
        DropboxCallbacks.onReceived = onDropboxCallback
        channelHandler = handler
        methodChannel = channel
        // A cold start reaches Dart only after the engine is up, so the token
        // waits here until Dart pulls it with `takePendingCaptureToken`.
        handler.setPendingCaptureToken(intent?.captureToken())
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        val token = intent.captureToken() ?: return
        channelHandler?.setPendingCaptureToken(token)
        methodChannel?.invokeMethod("receivePendingCapture", token)
    }

    // Decoding takes tens of milliseconds: off the UI thread, reply back on it.
    private fun handleQrDecode(call: MethodCall, result: MethodChannel.Result) {
        val bytes = call.argument<ByteArray>("bytes")
        val width = call.argument<Int>("width")
        val height = call.argument<Int>("height")
        val bytesPerRow = call.argument<Int>("bytesPerRow")
        if (call.method != "decode") return result.notImplemented()
        if (bytes == null || width == null || height == null || bytesPerRow == null) {
            return result.error("bad_args", "bytes, width, height, bytesPerRow required", null)
        }
        qrDecodeExecutor.execute {
            val text = QrDecoder.decode(bytes, width, height, bytesPerRow)
            runOnUiThread { result.success(text) }
        }
    }

    override fun onDestroy() {
        // A relaunch may already have replaced it: Android can destroy the old
        // activity after the new one is created.
        if (DropboxCallbacks.onReceived === onDropboxCallback) DropboxCallbacks.onReceived = null
        qrDecodeExecutor.shutdown()
        super.onDestroy()
    }

    @Suppress("DEPRECATION")
    private fun installerPackage(): String? = try {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            packageManager.getInstallSourceInfo(packageName).installingPackageName
        } else {
            packageManager.getInstallerPackageName(packageName)
        }
    } catch (e: Exception) {
        null
    }

    // One delivery per launch. A recreated activity, or a relaunch from recents,
    // would otherwise replay a used token and be told its capture expired.
    private fun Intent.captureToken(): String? {
        val token = getStringExtra(EXTRA_CAPTURE_TOKEN)?.trim()
        removeExtra(EXTRA_CAPTURE_TOKEN)
        val replayed = flags and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY != 0
        return token?.takeIf { it.isNotEmpty() && !replayed }
    }
}
