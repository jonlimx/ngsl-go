package com.jonlimx.ngsl_go

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper

/** Keeps the user-started OAuth listener alive while the browser is foreground. */
open class LoginKeepAliveService : Service() {
    protected open val story = false
    protected open val baidu = false
    private val handler = Handler(Looper.getMainLooper())
    private val expiry = Runnable { stopSelf() }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val channelId = if (story) "story_generation" else if (baidu) "baidu_login" else "chatgpt_login"
        getSystemService(NotificationManager::class.java).createNotificationChannel(
            NotificationChannel(channelId, if (story) "故事生成" else if (baidu) "百度网盘连接" else "ChatGPT 登录", NotificationManager.IMPORTANCE_LOW)
        )
        val returnToApp = Intent(this, MainActivity::class.java).apply {
            this.flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
        }
        val notification = Notification.Builder(this, channelId)
            .setSmallIcon(R.drawable.ic_login_notification)
            .setContentTitle(if (story) "正在生成故事" else if (baidu) "正在连接百度网盘" else "正在连接 ChatGPT")
            .setContentText(if (story) "可以切换应用，故事完成后会自动保存。" else "请完成浏览器授权，然后返回 NGSL Go。")
            .setContentIntent(PendingIntent.getActivity(this, 0, returnToApp,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE))
            .setOngoing(true)
            .build()
        if (Build.VERSION.SDK_INT >= 34) {
            startForeground(if (story) 14552 else if (baidu) 14553 else 14551, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE)
        } else {
            startForeground(if (story) 14552 else if (baidu) 14553 else 14551, notification)
        }
        handler.removeCallbacks(expiry)
        // Also expires if the Dart engine stops unexpectedly. No persistent service.
        handler.postDelayed(expiry, (if (story) 12 else 6) * 60 * 1000L)
        return START_NOT_STICKY
    }

    override fun onDestroy() {
        handler.removeCallbacks(expiry)
        stopForeground(STOP_FOREGROUND_REMOVE)
        super.onDestroy()
    }

    override fun onBind(intent: Intent?): IBinder? = null
}

class StoryKeepAliveService : LoginKeepAliveService() {
    override val story = true
}

class BaiduLoginKeepAliveService : LoginKeepAliveService() {
    override val baidu = true
}
