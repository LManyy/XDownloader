package com.xdownloader.x_downloader

import android.Manifest
import android.app.Activity
import android.content.Context
import android.content.pm.PackageManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.lang.ref.WeakReference

/** 统一注册分享、分享事件和前台服务通道；所有可变状态仅在主线程访问。 */
class ShareChannelHub(context: Context, messenger: BinaryMessenger) {
    private val context = context.applicationContext
    private val mainHandler = Handler(Looper.getMainLooper())
    private val shareChannel = MethodChannel(messenger, "com.xdownloader/share")
    private val eventChannel = EventChannel(messenger, "com.xdownloader/share_events")
    private val serviceChannel = MethodChannel(messenger, "com.xdownloader/foreground_service")
    private var eventSink: EventChannel.EventSink? = null
    private val pendingShares = java.util.ArrayDeque<Map<String, Any>>()
    private var activeShareId: Long? = null
    private var shareActivity: WeakReference<Activity>? = null
    private var permissionActivity: WeakReference<Activity>? = null
    private var permissionResult: MethodChannel.Result? = null

    init {
        shareChannel.setMethodCallHandler { call, result ->
            onMainThread {
                when (call.method) {
                    "consumePendingShare" -> {
                        val payload = pendingShares.pollFirst()
                        result.success(payload)
                    }
                    "finishShareActivity" -> {
                        val eventId = call.argument<Number>("eventId")?.toLong()
                        if (eventId == activeShareId) {
                            shareActivity?.get()?.takeUnless { it.isFinishing || it.isDestroyed }?.finish()
                        }
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }
        }
        eventChannel.setStreamHandler(object : EventChannel.StreamHandler {
            override fun onListen(arguments: Any?, events: EventChannel.EventSink) {
                onMainThread { eventSink = events }
            }

            override fun onCancel(arguments: Any?) {
                onMainThread { eventSink = null }
            }
        })
        serviceChannel.setMethodCallHandler { call, result ->
            onMainThread { handleServiceCall(call, result) }
        }
    }

    fun dispatchShare(text: String, fromShareOverlay: Boolean) {
        onMainThread {
            val payload = mapOf(
                "text" to text,
                "fromShareOverlay" to fromShareOverlay,
                "timestampMs" to (++nextShareId),
            )
            activeShareId = payload["timestampMs"] as Long
            val sink = eventSink
            if (sink != null) {
                // 事件直达 Flutter 时清除旧缓存，避免稍后消费时重复或倒序处理。
                sink.success(payload)
            } else {
                pendingShares.addLast(payload)
            }
        }
    }

    fun attachShareActivity(activity: Activity) {
        onMainThread { shareActivity = WeakReference(activity) }
    }

    fun detachShareActivity(activity: Activity) {
        onMainThread {
            if (shareActivity?.get() === activity) shareActivity = null
        }
    }

    fun attachPermissionActivity(activity: Activity) {
        onMainThread {
            if (permissionActivity?.get() !== activity) completePermissionRequest(false)
            permissionActivity = WeakReference(activity)
        }
    }

    fun detachPermissionActivity(activity: Activity) {
        onMainThread {
            if (permissionActivity?.get() === activity) {
                permissionActivity = null
                // 宿主解绑即结束未完成请求，避免长期持有 Flutter 回调。
                completePermissionRequest(false)
            }
        }
    }

    private fun handleServiceCall(call: MethodCall, result: MethodChannel.Result) {
        try {
            when (call.method) {
                "updateProgress" -> {
                    DownloadForegroundService.startOrUpdate(
                        context,
                        requiredInt(call, "activeCount"),
                        requiredInt(call, "totalCount"),
                        requiredInt(call, "progressPercent"),
                        requireNotNull(call.argument<String>("title")) { "缺少参数：title" },
                        requireNotNull(call.argument<String>("subtitle")) { "缺少参数：subtitle" },
                    )
                    result.success(null)
                }
                "stopService" -> {
                    DownloadForegroundService.stop(context)
                    result.success(null)
                }
                "requestNotificationPermission" -> requestNotificationPermission(result)
                else -> result.notImplemented()
            }
        } catch (error: Exception) {
            result.error("FOREGROUND_SERVICE_ERROR", error.message, null)
        }
    }

    private fun requiredInt(call: MethodCall, key: String): Int =
        requireNotNull(call.argument<Int>(key)) { "缺少整数参数：$key" }

    private fun requestNotificationPermission(result: MethodChannel.Result) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU ||
            context.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) ==
            PackageManager.PERMISSION_GRANTED
        ) {
            result.success(true)
            return
        }
        val host = permissionActivity?.get()?.takeUnless { it.isFinishing || it.isDestroyed }
        if (host == null) {
            result.success(false)
            return
        }
        if (permissionResult != null) {
            result.error("PERMISSION_REQUEST_IN_PROGRESS", "通知权限请求正在进行。", null)
            return
        }
        permissionResult = result
        try {
            host.requestPermissions(
                arrayOf(Manifest.permission.POST_NOTIFICATIONS),
                NOTIFICATION_PERMISSION_REQUEST_CODE,
            )
        } catch (error: Exception) {
            permissionResult = null
            result.error("NOTIFICATION_PERMISSION_FAILED", error.message, null)
        }
    }

    /** 由权限宿主的权限回调转发；无关请求返回 false。 */
    fun handlePermissionResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ): Boolean {
        if (requestCode != NOTIFICATION_PERMISSION_REQUEST_CODE) return false
        val index = permissions.indexOf(Manifest.permission.POST_NOTIFICATIONS)
        val granted = index >= 0 &&
            grantResults.getOrNull(index) == PackageManager.PERMISSION_GRANTED
        onMainThread { completePermissionRequest(granted) }
        return true
    }

    private fun completePermissionRequest(granted: Boolean) {
        val result = permissionResult
        permissionResult = null
        result?.success(granted)
    }

    private fun onMainThread(action: () -> Unit) {
        if (Looper.myLooper() == Looper.getMainLooper()) action()
        else mainHandler.post { action() }
    }

    companion object {
        // 与存储通道的目录选择请求码分开，便于宿主独立转发。
        private var nextShareId = System.currentTimeMillis()
        const val NOTIFICATION_PERMISSION_REQUEST_CODE = 0x5845
    }
}
