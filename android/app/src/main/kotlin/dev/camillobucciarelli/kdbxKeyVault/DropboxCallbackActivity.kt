package dev.camillobucciarelli.kdbxKeyVault

import android.app.Activity
import android.content.Intent
import android.os.Bundle

/**
 * Receives the Dropbox sign-in callback (issue #296), queues it for Dart and
 * brings Custode forward as its launcher icon would. Any app can open this
 * scheme: Dart decides whether to trust the URL. It must never be logged.
 */
class DropboxCallbackActivity : Activity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        intent?.dataString?.let(DropboxCallbacks::add)
        startActivity(
            Intent(this, MainActivity::class.java)
                .setAction(Intent.ACTION_MAIN)
                .addCategory(Intent.CATEGORY_LAUNCHER)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP),
        )
        finish()
    }
}

/**
 * Callbacks Dart has not taken yet, in this process only. Main thread only.
 * [onReceived] carries no URL: Dart always takes the queue, so a callback that
 * also started the app is seen once.
 */
object DropboxCallbacks {
    private val urls = mutableListOf<String>()
    var onReceived: (() -> Unit)? = null

    fun add(url: String) {
        urls += url
        onReceived?.invoke()
    }

    fun takeAll(): List<String> = urls.toList().also { urls.clear() }
}
