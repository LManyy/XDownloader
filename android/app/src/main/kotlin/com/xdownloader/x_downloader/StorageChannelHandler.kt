package com.xdownloader.x_downloader

import android.app.Activity
import android.content.ClipData
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.os.Handler
import android.os.Looper
import android.provider.MediaStore
import android.widget.Toast
import androidx.core.content.FileProvider
import androidx.documentfile.provider.DocumentFile
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.IOException
import java.lang.ref.WeakReference
import java.util.concurrent.Executors

/** 存储通道：由宿主转发 Activity 的绑定、解绑及目录选择结果。 */
class StorageChannelHandler(context: Context, messenger: BinaryMessenger) :
    MethodChannel.MethodCallHandler {
    private val context = context.applicationContext
    private val mainHandler = Handler(Looper.getMainLooper())
    private val executor = Executors.newSingleThreadExecutor()
    private val channel = MethodChannel(messenger, CHANNEL_NAME)
    private val completedOutputs = context.getSharedPreferences("completed_outputs", Context.MODE_PRIVATE)
    private val journal = context.getSharedPreferences("pending_outputs", Context.MODE_PRIVATE)

    private fun trackOutput(uri: Uri) {
        check(journal.edit().putBoolean(uri.toString(), true).commit()) { "无法记录未完成输出。" }
    }

    private fun forgetOutput(uri: Uri) {
        check(journal.edit().remove(uri.toString()).commit()) { "无法提交输出状态。" }
    }

    private fun recoverOutputs() {
        for (key in journal.all.keys.toList()) {
            try {
                val uri = Uri.parse(key)
                if (completedOutputs.all.values.contains(key)) {
                    forgetOutput(uri)
                    continue
                }
                if (uri.authority == MediaStore.AUTHORITY && Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                    // 已发布文件保留，未发布或已不存在的记录可回收。
                    val pending = context.contentResolver.query(uri,
                        arrayOf(MediaStore.MediaColumns.IS_PENDING), null, null, null)?.use {
                        it.moveToFirst() && it.getInt(0) != 0
                    } ?: false
                    if (pending) context.contentResolver.delete(uri, null, null)
                } else {
                    val document = DocumentFile.fromSingleUri(context, uri)
                    if (document?.exists() == true && !document.delete()) {
                        throw IOException("无法回收上次未完成的输出。")
                    }
                }
                forgetOutput(uri)
            } catch (_: SecurityException) {
                try { forgetOutput(Uri.parse(key)) } catch (_: Exception) { }
            } catch (_: Exception) {
            }
        }
    }
    private var activityRef: WeakReference<Activity>? = null
    private var directoryResult: MethodChannel.Result? = null

    init {
        // 单线程队列确保恢复发生在本次保存之前。
        executor.execute { try { recoverOutputs() } catch (error: Exception) {
            android.util.Log.w("XDownloader", "恢复未完成输出失败", error)
        } }
        channel.setMethodCallHandler(this)
    }

    fun attachActivity(activity: Activity) {
        activityRef = WeakReference(activity)
    }

    fun detachActivity(activity: Activity) {
        // 配置变更时保留待处理结果，供重新绑定的 Activity 转发返回值。
        if (activityRef?.get() === activity) {
            activityRef = null
        }
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        // 所有通道回复和界面操作均交回主线程。
        mainHandler.post {
            try {
                when (call.method) {
                    "saveFile" -> {
                        val sourcePath = requiredString(call, "sourcePath")
                        val fileName = requiredString(call, "fileName")
                        val mimeType = requiredString(call, "mimeType")
                        require(fileName != "." && fileName != ".." &&
                            !fileName.contains('/') && !fileName.contains('\\')) {
                            "fileName 必须是文件名，不能包含目录。"
                        }
                        val treeUri = call.argument<String>("customTreeUri")
                        executor.execute {
                            try {
                                val source = File(sourcePath)
                                require(source.isFile) { "源文件不存在：$sourcePath" }
                                val outputKey = "${treeUri.orEmpty()}:$fileName"
                                val existing = completedOutputs.getString(outputKey, null)
                                if (existing != null && DocumentFile.fromSingleUri(context, Uri.parse(existing))?.exists() == true) {
                                    mainHandler.post { result.success(existing) }
                                    return@execute
                                }
                                val savedPath = when {
                                    !treeUri.isNullOrBlank() ->
                                        saveToTree(source, fileName, mimeType, treeUri, outputKey)
                                    Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q ->
                                        saveToMediaStore(source, fileName, mimeType, outputKey)
                                    else -> saveToExternalFiles(source, fileName)
                                }
                                mainHandler.post { result.success(savedPath) }
                            } catch (error: Exception) {
                                mainHandler.post {
                                    result.error("SAVE_FILE_FAILED", error.message, null)
                                }
                            }
                        }
                    }
                    "defaultDirectory" -> result.success(
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) "Download/XDownloader"
                        else File(context.getExternalFilesDir(Environment.DIRECTORY_DOWNLOADS), "XDownloader").absolutePath
                    )
                    "pickDirectory" -> pickDirectory(result)
                    "shareLogFile" -> {
                        shareLogFile(
                            requiredString(call, "filePath"),
                            requiredString(call, "subject"),
                        )
                        result.success(null)
                    }
                    "showToast" -> {
                        Toast.makeText(
                            context, requiredString(call, "message"), Toast.LENGTH_SHORT,
                        ).show()
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            } catch (error: Exception) {
                result.error("STORAGE_ERROR", error.message, null)
            }
        }
    }

    private fun requiredString(call: MethodCall, key: String): String =
        requireNotNull(call.argument<String>(key)) { "缺少字符串参数：$key" }.also {
            require(it.isNotBlank()) { "参数不能为空：$key" }
        }

    private fun uniqueName(fileName: String, exists: (String) -> Boolean): String {
        val dot = fileName.lastIndexOf('.').takeIf { it > 0 } ?: fileName.length
        val base = fileName.substring(0, dot)
        val extension = fileName.substring(dot)
        var candidate = fileName
        var index = 1
        while (exists(candidate)) {
            candidate = "${base}_${index++}$extension"
        }
        return candidate
    }

    private fun saveToTree(
        source: File, fileName: String, mimeType: String, treeUri: String, outputKey: String,
    ): String {
        val directory = DocumentFile.fromTreeUri(context, Uri.parse(treeUri))
            ?: throw IOException("无法打开自定义目录。")
        require(directory.isDirectory && directory.canWrite()) { "自定义目录不可写。" }
        val name = uniqueName(fileName) { directory.findFile(it) != null }
        val document = directory.createFile(mimeType, name)
            ?: throw IOException("无法创建目标文件。")
        try {
            trackOutput(document.uri)
            source.inputStream().use { input ->
                val output = context.contentResolver.openOutputStream(document.uri)
                    ?: throw IOException("无法打开目标文件输出流。")
                output.use { input.copyTo(it) }
            }
            check(completedOutputs.edit().putString(outputKey, document.uri.toString()).commit()) {
                "无法提交保存结果。"
            }
            forgetOutput(document.uri)
            // 返回真实 URI，兼容云端文档提供方调整文件名的情况。
            return document.uri.toString()
        } catch (error: Exception) {
            try {
                if (document.delete()) {
                    try { forgetOutput(document.uri) } catch (_: Exception) { }
                } else {
                    error.addSuppressed(IOException("无法删除未完成文件。"))
                }
            } catch (cleanupError: Exception) {
                error.addSuppressed(cleanupError)
            }
            throw error
        }
    }

    @android.annotation.TargetApi(Build.VERSION_CODES.Q)
    private fun saveToMediaStore(source: File, fileName: String, mimeType: String, outputKey: String): String {
        val resolver = context.contentResolver
        val values = ContentValues().apply {
            put(MediaStore.Downloads.DISPLAY_NAME, fileName)
            put(MediaStore.Downloads.MIME_TYPE, mimeType)
            put(MediaStore.Downloads.RELATIVE_PATH, Environment.DIRECTORY_DOWNLOADS + "/XDownloader")
            put(MediaStore.Downloads.IS_PENDING, 1)
        }
        val uri = resolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, values)
            ?: throw IOException("无法创建下载记录。")
        try {
            trackOutput(uri)
            source.inputStream().use { input ->
                val output = resolver.openOutputStream(uri)
                    ?: throw IOException("无法打开下载输出流。")
                output.use { input.copyTo(it) }
            }
            // 查询系统实际分配的名称，避免重名时返回错误的展示路径。
            val actualName = resolver.query(
                uri, arrayOf(MediaStore.Downloads.DISPLAY_NAME), null, null, null,
            )?.use { cursor ->
                if (cursor.moveToFirst()) cursor.getString(0) else null
            } ?: throw IOException("无法读取保存后的文件名。")
            val published = resolver.update(uri, ContentValues().apply {
                put(MediaStore.Downloads.IS_PENDING, 0)
            }, null, null)
            if (published <= 0) throw IOException("无法发布下载文件。")
            check(completedOutputs.edit().putString(outputKey, uri.toString()).commit()) {
                "无法提交保存结果。"
            }
            forgetOutput(uri)
            return "${Environment.DIRECTORY_DOWNLOADS}/XDownloader/$actualName"
        } catch (error: Exception) {
            try {
                if (resolver.delete(uri, null, null) > 0) {
                    try { forgetOutput(uri) } catch (_: Exception) { }
                }
            } catch (cleanupError: Exception) {
                error.addSuppressed(cleanupError)
            }
            throw error
        }
    }

    private fun saveToExternalFiles(source: File, fileName: String): String {
        val root = context.getExternalFilesDir(Environment.DIRECTORY_DOWNLOADS)
            ?: throw IOException("应用外部下载目录不可用。")
        val directory = File(root, "XDownloader")
        if (!directory.isDirectory && !directory.mkdirs()) throw IOException("无法创建下载目录。")
        // 原子创建空文件，防止其他写入者在重名检查后抢占路径。
        var destination: File
        do {
            destination = File(directory, uniqueName(fileName) { File(directory, it).exists() })
        } while (!destination.createNewFile())
        try {
            source.inputStream().use { input ->
                destination.outputStream().use { input.copyTo(it) }
            }
            return destination.absolutePath
        } catch (error: Exception) {
            if (!destination.delete()) error.addSuppressed(IOException("无法删除未完成文件。"))
            throw error
        }
    }

    @Suppress("DEPRECATION")
    private fun pickDirectory(result: MethodChannel.Result) {
        val host = activityRef?.get()
        if (host == null || host.isFinishing || host.isDestroyed) {
            result.error("NO_ACTIVITY", "没有可用的 Activity。", null)
            return
        }
        if (directoryResult != null) {
            result.error("PICK_DIRECTORY_IN_PROGRESS", "已有目录选择请求正在进行。", null)
            return
        }
        directoryResult = result
        try {
            host.startActivityForResult(Intent(Intent.ACTION_OPEN_DOCUMENT_TREE).apply {
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or
                    Intent.FLAG_GRANT_WRITE_URI_PERMISSION or
                    Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION)
            }, PICK_DIRECTORY_REQUEST_CODE)
        } catch (error: Exception) {
            directoryResult = null
            result.error("PICK_DIRECTORY_FAILED", error.message, null)
        }
    }

    fun handleActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        if (requestCode != PICK_DIRECTORY_REQUEST_CODE) return false
        val result = directoryResult ?: return false
        directoryResult = null
        mainHandler.post {
            val uri = data?.data
            if (resultCode != Activity.RESULT_OK || uri == null) {
                result.success(null)
            } else {
                try {
                    context.contentResolver.takePersistableUriPermission(
                        uri, Intent.FLAG_GRANT_READ_URI_PERMISSION or
                            Intent.FLAG_GRANT_WRITE_URI_PERMISSION,
                    )
                    val displayName = DocumentFile.fromTreeUri(context, uri)?.name
                        ?.takeIf { it.isNotBlank() } ?: "自定义目录"
                    result.success(mapOf("treeUri" to uri.toString(), "displayName" to displayName))
                } catch (error: Exception) {
                    result.error("PICK_DIRECTORY_FAILED", error.message, null)
                }
            }
        }
        return true
    }

    private fun shareLogFile(filePath: String, subject: String) {
        val file = File(filePath)
        require(file.isFile) { "日志文件不存在。" }
        val uri = FileProvider.getUriForFile(context, "${context.packageName}.fileprovider", file)
        val sendIntent = Intent(Intent.ACTION_SEND).apply {
            type = "text/plain"
            putExtra(Intent.EXTRA_STREAM, uri)
            putExtra(Intent.EXTRA_SUBJECT, subject)
            clipData = ClipData.newRawUri("日志文件", uri)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
        val chooser = Intent.createChooser(sendIntent, subject).apply {
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
        val host = activityRef?.get()?.takeUnless { it.isFinishing || it.isDestroyed }
        if (host != null) host.startActivity(chooser) else {
            chooser.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            context.startActivity(chooser)
        }
    }

    /** 仅在通道永久销毁时调用；配置变更只需解绑 Activity。 */
    fun dispose() {
        channel.setMethodCallHandler(null)
        activityRef = null
        val pending = directoryResult
        directoryResult = null
        mainHandler.post { pending?.error("CHANNEL_CLOSED", "存储通道已关闭。", null) }
        executor.shutdown()
    }

    companion object {
        const val CHANNEL_NAME = "com.xdownloader/storage"
        const val PICK_DIRECTORY_REQUEST_CODE = 0x5844
    }
}
