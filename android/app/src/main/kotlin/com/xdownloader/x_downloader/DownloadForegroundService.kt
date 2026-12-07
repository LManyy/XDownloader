package com.xdownloader.x_downloader

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import androidx.core.app.NotificationCompat
import androidx.core.content.ContextCompat

/** 通过持续通知展示下载总进度，由下载管理器负责启动、更新及停止。 */
class DownloadForegroundService : Service() {
    override fun onCreate() {
        super.onCreate()
        // 最低支持 API 26，通知渠道在服务创建时统一注册。
        val channel = NotificationChannel(
            CHANNEL_ID, "下载进度", NotificationManager.IMPORTANCE_LOW,
        ).apply {
            setSound(null, null)
            enableVibration(false)
        }
        getSystemService(NotificationManager::class.java).createNotificationChannel(channel)
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val activeCount = (intent?.getIntExtra(EXTRA_ACTIVE_COUNT, 0) ?: 0).coerceAtLeast(0)
        val totalCount = (intent?.getIntExtra(EXTRA_TOTAL_COUNT, 0) ?: 0).coerceAtLeast(0)
        val progressPercent = intent?.getIntExtra(EXTRA_PROGRESS_PERCENT, 0) ?: 0
        val title = intent?.getStringExtra(EXTRA_TITLE).orEmpty().ifBlank { "正在下载" }
        val subtitle = intent?.getStringExtra(EXTRA_SUBTITLE).orEmpty()
        val launchIntent = Intent(this, MainActivity::class.java).apply {
            addFlags(Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP)
        }
        val pendingIntent = PendingIntent.getActivity(
            this, 0, launchIntent, PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        val notification = NotificationCompat.Builder(this, CHANNEL_ID)
            .setContentTitle(title)
            .setContentText(subtitle.ifBlank { "正在下载 $activeCount 项，共 $totalCount 项" })
            .setSubText("正在下载 $activeCount 项，共 $totalCount 项")
            .setSmallIcon(android.R.drawable.stat_sys_download)
            .setContentIntent(pendingIntent)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setSilent(true)
            .setProgress(100, progressPercent.coerceIn(0, 100), progressPercent <= 0)
            .build()
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            startForeground(NOTIFICATION_ID, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC)
        } else {
            startForeground(NOTIFICATION_ID, notification)
        }
        // 进程重启后由下载管理器恢复任务，避免无任务时重复启动服务。
        return START_NOT_STICKY
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onDestroy() {
        stopForeground(STOP_FOREGROUND_REMOVE)
        super.onDestroy()
    }

    // Android 15 起数据同步前台服务有运行时限，收到超时回调后及时退出。
    override fun onTimeout(startId: Int, fgsType: Int) {
        stopForeground(STOP_FOREGROUND_REMOVE)
        stopSelf()
    }

    companion object {
        const val CHANNEL_ID = "xdownloader_download_channel"
        private const val NOTIFICATION_ID = 5844
        private const val EXTRA_ACTIVE_COUNT = "activeCount"
        private const val EXTRA_TOTAL_COUNT = "totalCount"
        private const val EXTRA_PROGRESS_PERCENT = "progressPercent"
        private const val EXTRA_TITLE = "title"
        private const val EXTRA_SUBTITLE = "subtitle"

        fun startOrUpdate(
            context: Context,
            activeCount: Int,
            totalCount: Int,
            progressPercent: Int,
            title: String,
            subtitle: String,
        ) {
            val intent = Intent(context, DownloadForegroundService::class.java).apply {
                putExtra(EXTRA_ACTIVE_COUNT, activeCount)
                putExtra(EXTRA_TOTAL_COUNT, totalCount)
                putExtra(EXTRA_PROGRESS_PERCENT, progressPercent)
                putExtra(EXTRA_TITLE, title)
                putExtra(EXTRA_SUBTITLE, subtitle)
            }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                ContextCompat.startForegroundService(context, intent)
            } else {
                context.startService(intent)
            }
        }

        fun stop(context: Context) {
            context.stopService(Intent(context, DownloadForegroundService::class.java))
        }
    }
}
