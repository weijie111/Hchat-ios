package com.qingniao.im

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder

/** 仅前台接通且已获授权时启动。消息保活服务无需录音或相机权限。 */
class CallCaptureService : Service() {
    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (Build.VERSION.SDK_INT < 26 || intent == null) {
            stopSelf(startId)
            return START_NOT_STICKY
        }
        try {
            val channel = "hchat_active_call"
            (getSystemService(NOTIFICATION_SERVICE) as NotificationManager).createNotificationChannel(
                NotificationChannel(channel, "正在通话", NotificationManager.IMPORTANCE_LOW)
            )
            val open = Intent(this, MainActivity::class.java)
                .addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP)
            val notification = Notification.Builder(this, channel)
                .setSmallIcon(R.drawable.ic_keep_alive)
                .setContentTitle("正在通话")
                .setContentText("点击返回通话")
                .setContentIntent(PendingIntent.getActivity(this, 4713, open, PendingIntent.FLAG_IMMUTABLE))
                .setCategory(Notification.CATEGORY_CALL)
                .setOngoing(true)
                .build()
            if (Build.VERSION.SDK_INT >= 30) {
                var types = ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE
                if (intent.getBooleanExtra("video", false)) {
                    types = types or ServiceInfo.FOREGROUND_SERVICE_TYPE_CAMERA
                }
                startForeground(4713, notification, types)
            } else {
                startForeground(4713, notification)
            }
        } catch (_: Exception) {
            // 系统可能在启动期间撤销授权或把应用切到后台。
            stopSelf(startId)
        }
        return START_NOT_STICKY
    }
}
