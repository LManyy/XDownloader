package com.xdownloader.x_downloader

import android.content.Intent
import android.os.Bundle
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.android.FlutterActivityLaunchConfigs

class ShareReceiverActivity : FlutterActivity() {
    private val app: XDownloaderApplication
        get() = application as XDownloaderApplication

    override fun getCachedEngineId(): String = XDownloaderApplication.SHARED_ENGINE_ID

    override fun shouldDestroyEngineWithHost(): Boolean = false

    override fun getBackgroundMode(): FlutterActivityLaunchConfigs.BackgroundMode =
        FlutterActivityLaunchConfigs.BackgroundMode.transparent

    override fun onCreate(savedInstanceState: Bundle?) {
        // 透明分享宿主与主页面复用同一个引擎。
        (application as XDownloaderApplication).ensureSharedEngine()
        super.onCreate(savedInstanceState)
        attachChannels()
        if (savedInstanceState == null) handleShareIntent(intent)
    }

    override fun onStart() {
        super.onStart()
        attachChannels()
    }

    override fun onResume() {
        super.onResume()
        attachChannels()
    }

    private fun attachChannels() {
        app.shareHub.attachShareActivity(this)
        app.shareHub.attachPermissionActivity(this)
        app.storageHandler.attachActivity(this)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        handleShareIntent(intent)
    }

    private fun handleShareIntent(intent: Intent?) {
        val text = if (intent?.action == Intent.ACTION_SEND &&
            intent.type?.startsWith("text/plain", ignoreCase = true) == true) {
            intent.getCharSequenceExtra(Intent.EXTRA_TEXT)?.toString()?.takeIf { it.isNotBlank() }
                ?: intent.getCharSequenceExtra(Intent.EXTRA_SUBJECT)?.toString()
                    ?.takeIf { it.isNotBlank() }
                ?: intent.clipData?.takeIf { it.itemCount > 0 }?.getItemAt(0)?.text?.toString()
        } else {
            null
        }
        if (text.isNullOrBlank()) {
            finish()
            return
        }
        app.shareHub.dispatchShare(text, fromShareOverlay = true)
    }

    override fun onDestroy() {
        app.shareHub.detachShareActivity(this)
        app.shareHub.detachPermissionActivity(this)
        app.storageHandler.detachActivity(this)
        super.onDestroy()
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (!app.storageHandler.handleActivityResult(requestCode, resultCode, data)) {
            super.onActivityResult(requestCode, resultCode, data)
        }
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ) {
        if (!app.shareHub.handlePermissionResult(requestCode, permissions, grantResults)) {
            super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        }
    }
}
