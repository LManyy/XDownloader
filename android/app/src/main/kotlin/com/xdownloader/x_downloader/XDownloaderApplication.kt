package com.xdownloader.x_downloader

import android.app.Application
import android.os.Looper
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.FlutterEngineCache
import io.flutter.embedding.engine.dart.DartExecutor

/** 应用持有共享引擎，分享页面退出后继续承载后台下载。 */
class XDownloaderApplication : Application() {
    lateinit var storageHandler: StorageChannelHandler
        private set
    lateinit var shareHub: ShareChannelHub
        private set

    /** 宿主须在主线程获取引擎，并关闭随宿主销毁引擎的行为。 */
    fun ensureSharedEngine(): FlutterEngine {
        val cache = FlutterEngineCache.getInstance()
        cache.get(SHARED_ENGINE_ID)?.let { return it }
        check(Looper.myLooper() == Looper.getMainLooper()) { "共享引擎必须在主线程创建。" }

        // 构造时自动注册第三方插件，无需再次调用插件注册器。
        val engine = FlutterEngine(this)
        engine.dartExecutor.executeDartEntrypoint(DartExecutor.DartEntrypoint.createDefault())
        val messenger = engine.dartExecutor.binaryMessenger
        storageHandler = StorageChannelHandler(this, messenger)
        shareHub = ShareChannelHub(this, messenger)
        cache.put(SHARED_ENGINE_ID, engine)
        return engine
    }

    companion object {
        const val SHARED_ENGINE_ID = "xdownloader_shared_engine"
    }
}
