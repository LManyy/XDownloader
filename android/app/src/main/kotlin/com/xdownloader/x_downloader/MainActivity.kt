package com.xdownloader.x_downloader

import android.content.Intent
import android.os.Bundle
import io.flutter.embedding.android.FlutterActivity

class MainActivity : FlutterActivity() {
    private val app: XDownloaderApplication
        get() = application as XDownloaderApplication

    override fun getCachedEngineId(): String = XDownloaderApplication.SHARED_ENGINE_ID

    override fun shouldDestroyEngineWithHost(): Boolean = false

    override fun onCreate(savedInstanceState: Bundle?) {
        // Flutter 宿主初始化前必须准备好缓存引擎。
        (application as XDownloaderApplication).ensureSharedEngine()
        super.onCreate(savedInstanceState)
    }

    override fun onStart() {
        super.onStart()
        attachChannels()
    }

    private var engineEvicted = false

    override fun detachFromFlutterEngine() {
        engineEvicted = true
        super.detachFromFlutterEngine()
    }

    override fun onResume() {
        super.onResume()
        if (engineEvicted) {
            engineEvicted = false
            recreate()
            return
        }
        attachChannels()
    }

    private fun attachChannels() {
        app.storageHandler.attachActivity(this)
        app.shareHub.attachPermissionActivity(this)
    }

    override fun onDestroy() {
        app.storageHandler.detachActivity(this)
        app.shareHub.detachPermissionActivity(this)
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
