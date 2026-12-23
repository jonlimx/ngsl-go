package com.jonlimx.ngsl_go

import android.content.Intent
import android.net.Uri
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

/** A dedicated callback: never consume RAZ Reader or ChatGPT redirects. */
class BaiduOAuthReturn(private val activity: MainActivity, engine: FlutterEngine,
                       private val online: () -> Boolean) {
    private val channel = MethodChannel(engine.dartExecutor.binaryMessenger,
        "com.jonlimx.ngsl_go/baidu_auth")
    private var pending = false

    init {
        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "prepareAuth" -> {
                    if (!online()) result.error("OFFLINE", "墨水屏模式完全离线。", null)
                    else {
                        try {
                            activity.startForegroundService(Intent(activity, BaiduLoginKeepAliveService::class.java))
                            pending = true
                            result.success(null)
                        } catch (_: Exception) {
                            pending = false
                            result.error("AUTH_START_FAILED", "无法保持百度授权流程，请改用手动授权。", null)
                        }
                    }
                }
                "stopAuth" -> { cancel(); result.success(null) }
                else -> result.notImplemented()
            }
        }
    }

    fun receive(intent: Intent?): Boolean {
        val uri = intent?.data ?: return false
        if (!matches(uri)) return false
        // Avoid retaining a token in the Activity's current Intent. Unexpected
        // or cold-start callbacks are discarded unless this process has an
        // outstanding authorization request; Dart also checks nonce and expiry.
        val url = uri.toString()
        intent.data = null
        if (pending && online() && url.length <= 16384) {
            channel.invokeMethod("oauthReturn", url)
        }
        return true
    }

    fun cancel() {
        pending = false
        activity.stopService(Intent(activity, BaiduLoginKeepAliveService::class.java))
    }
    fun dispose() { cancel(); channel.setMethodCallHandler(null) }

    companion object {
        fun matches(uri: Uri): Boolean = uri.scheme == "ngslgo" &&
            uri.host == "baidu-oauth" && uri.path == "/return" &&
            uri.port == -1 && uri.userInfo == null && uri.query == null
    }
}
