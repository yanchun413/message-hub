package net.messagehub.message_hub

import android.app.Activity
import android.app.ActivityManager
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.net.Uri
import android.os.BatteryManager
import android.os.Build
import android.os.StatFs
import android.provider.DocumentsContract
import android.provider.DocumentsContract.Document
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.util.UUID
import java.util.concurrent.Executors

/** A selected SAF tree is local to this phone. Only random entry handles cross the network. */
class PhoneSharing(private val host: Activity) {
    private val resolver get() = host.contentResolver
    private val worker = Executors.newSingleThreadExecutor()
    private var picker: MethodChannel.Result? = null
    private val read = Intent.FLAG_GRANT_READ_URI_PERMISSION
    private val request = 39762
    private data class ShareNode(val connection: String, val root: String, val doc: String,
                             val folder: Boolean, val name: String)
    private val handles = object : LinkedHashMap<String, ShareNode>(128, 0.75f, true) {
        override fun removeEldestEntry(eldest: MutableMap.MutableEntry<String, ShareNode>?): Boolean = size > 4096
    }

    @Suppress("DEPRECATION")
    fun handle(call: MethodCall, result: MethodChannel.Result) {
        if (call.method == "pick") {
            if (picker != null) return result.error("busy", "目录选择器正在使用", null)
            picker = result
            try {
                host.startActivityForResult(Intent(Intent.ACTION_OPEN_DOCUMENT_TREE).apply {
                    addFlags(read or Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION or Intent.FLAG_GRANT_PREFIX_URI_PERMISSION)
                }, request)
            } catch (_: Exception) {
                picker = null
                result.error("picker", "无法打开系统目录选择器", null)
            }
            return
        }
        worker.execute {
            try {
                val value: Any? = when (call.method) {
                    "status" -> status()
                    "release" -> {
                        val key = call.argument<String>("connection")
                        handles.entries.removeAll { it.value.connection == key }
                        call.argument<String>("tree")?.let {
                            try { resolver.releasePersistableUriPermission(Uri.parse(it), read) }
                            catch (_: SecurityException) { }
                        }
                        true
                    }
                    "list", "copy" -> perform(call)
                    else -> error("unsupported")
                }
                host.runOnUiThread { result.success(value) }
            } catch (_: Exception) {
                host.runOnUiThread { result.error("access", "无法读取，请刷新目录并检查文件权限和剩余空间", null) }
            }
        }
    }

    fun onResult(code: Int, result: Int, intent: Intent?): Boolean {
        if (code != request) return false
        val callback = picker ?: return true
        picker = null
        val tree = intent?.data
        if (result != Activity.RESULT_OK || tree == null) {
            callback.success(null)
            return true
        }
        try {
            check(tree.scheme == "content" && DocumentsContract.isTreeUri(tree))
            resolver.takePersistableUriPermission(tree, read)
            val title = DocumentsContract.getTreeDocumentId(tree).substringAfterLast('/').substringAfterLast(':')
            callback.success(mapOf("tree" to tree.toString(), "name" to title.ifBlank { "已选择的目录" }))
        } catch (_: Exception) {
            callback.error("permission", "请选择支持读取授权的目录", null)
        }
        return true
    }

    private fun status(): Map<String, Any> {
        val mem = ActivityManager.MemoryInfo()
        (host.getSystemService(Context.ACTIVITY_SERVICE) as ActivityManager).getMemoryInfo(mem)
        val disk = StatFs(host.filesDir.path)
        val battery = host.registerReceiver(null, IntentFilter(Intent.ACTION_BATTERY_CHANGED))
        val level = battery?.getIntExtra(BatteryManager.EXTRA_LEVEL, -1) ?: -1
        val scale = battery?.getIntExtra(BatteryManager.EXTRA_SCALE, 100) ?: 100
        return mapOf("model" to Build.MODEL, "android" to Build.VERSION.RELEASE,
            "battery_percent" to if (level >= 0 && scale > 0) 100 * level / scale else -1,
            "charging" to ((battery?.getIntExtra(BatteryManager.EXTRA_PLUGGED, 0) ?: 0) != 0),
            "memory_free" to mem.availMem, "memory_total" to mem.totalMem,
            "storage_free" to disk.availableBytes, "storage_total" to disk.totalBytes)
    }

    private fun perform(call: MethodCall): Any {
        val connection = requireNotNull(call.argument<String>("connection"))
        val root = requireNotNull(call.argument<String>("tree"))
        val tree = Uri.parse(root)
        val item = call.argument<String>("item") ?: ""
        val entry = if (item.isEmpty()) {
            ShareNode(connection, root, DocumentsContract.getTreeDocumentId(tree), true, "")
        } else requireNotNull(handles[item])
        check(entry.connection == connection && entry.root == root)
        if (call.method == "copy") {
            check(!entry.folder)
            val uri = DocumentsContract.buildDocumentUriUsingTree(tree, entry.doc)
            val file = File.createTempFile("mh-share-", ".bin", host.cacheDir)
            try {
                val limit = minOf(10_000_000_000L, host.cacheDir.usableSpace - 64L * 1024 * 1024)
                requireNotNull(resolver.openInputStream(uri)).use { input ->
                    file.outputStream().use { output ->
                        val buf = ByteArray(256 * 1024)
                        var total = 0L
                        while (true) {
                            val n = input.read(buf)
                            if (n < 0) break
                            total += n
                            check(total <= limit)
                            output.write(buf, 0, n)
                        }
                    }
                }
                return mapOf("path" to file.absolutePath, "name" to entry.name)
            } catch (e: Exception) {
                file.delete()
                throw e
            }
        }
        check(entry.folder)
        val offset = call.argument<Int>("offset") ?: 0
        val children = DocumentsContract.buildChildDocumentsUriUsingTree(tree, entry.doc)
        val columns = arrayOf(Document.COLUMN_DOCUMENT_ID, Document.COLUMN_DISPLAY_NAME,
            Document.COLUMN_MIME_TYPE, Document.COLUMN_SIZE, Document.COLUMN_LAST_MODIFIED)
        val rows = mutableListOf<Map<String, Any?>>()
        var next: Int? = null
        requireNotNull(resolver.query(children, columns, null, null, null)).use { c ->
            if (offset > 0) c.moveToPosition(offset - 1)
            while (c.moveToNext()) {
                if (rows.size == 50) {
                    next = offset + rows.size
                    break
                }
                val token = UUID.randomUUID().toString()
                val folder = c.getString(2) == Document.MIME_TYPE_DIR
                val name = c.getString(1) ?: "file"
                handles[token] = ShareNode(connection, root, c.getString(0), folder, name)
                rows.add(mapOf("item" to token, "name" to name.take(255), "folder" to folder,
                    "size" to if (folder || c.isNull(3)) null else c.getLong(3),
                    "modified_ms" to if (c.isNull(4)) null else c.getLong(4)))
            }
        }
        return mapOf("items" to rows, "next_offset" to next)
    }
}
