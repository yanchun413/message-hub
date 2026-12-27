package net.messagehub.message_hub

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.provider.DocumentsContract
import android.provider.DocumentsContract.Document
import android.webkit.MimeTypeMap
import io.flutter.plugin.common.MethodChannel
import java.io.File

/** A persistent write grant for explicit saves. PhoneSharing manages read grants separately. */
class SaveFolders(private val host: Activity) {
    private val preferences = host.getSharedPreferences("save_folders", Context.MODE_PRIVATE)
    private val resolver get() = host.contentResolver
    private val write = Intent.FLAG_GRANT_WRITE_URI_PERMISSION
    private val requestCode = 39763
    private var pending: Pair<String, MethodChannel.Result>? = null

    fun folder(device: String): Uri? = preferences.getString(device, null)?.let(Uri::parse)

    fun label(tree: Uri): String = DocumentsContract.getTreeDocumentId(tree)
        .replaceFirst("primary:", "内部存储 / ").ifBlank { "已选择的文件夹" }

    private fun releaseIfUnused(tree: Uri?) {
        if (tree != null && !preferences.all.containsValue(tree.toString())) {
            try { resolver.releasePersistableUriPermission(tree, write) } catch (_: SecurityException) {}
        }
    }

    fun reset(device: String, result: MethodChannel.Result) {
        val old = folder(device)
        preferences.edit().remove(device).apply()
        releaseIfUnused(old)
        result.success(null)
    }

    @Suppress("DEPRECATION")
    fun pick(device: String, result: MethodChannel.Result) {
        if (pending != null) return result.error("busy", "正在选择目录", null)
        pending = Pair(device, result)
        try {
            host.startActivityForResult(Intent(Intent.ACTION_OPEN_DOCUMENT_TREE).apply {
                addFlags(write or Intent.FLAG_GRANT_READ_URI_PERMISSION or
                    Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION or Intent.FLAG_GRANT_PREFIX_URI_PERMISSION)
            }, requestCode)
        } catch (_: Exception) {
            pending = null
            result.error("picker", "无法打开系统目录选择器", null)
        }
    }

    fun onResult(code: Int, status: Int, intent: Intent?): Boolean {
        if (code != requestCode) return false
        val (device, result) = pending ?: return true
        pending = null
        val tree = intent?.data
        if (status != Activity.RESULT_OK || tree == null) {
            result.success(null)
            return true
        }
        try {
            check(tree.scheme == "content" && DocumentsContract.isTreeUri(tree))
            val root = DocumentsContract.buildDocumentUriUsingTree(tree, DocumentsContract.getTreeDocumentId(tree))
            resolver.query(root, arrayOf(Document.COLUMN_FLAGS), null, null, null).use {
                check(it != null && it.moveToFirst() && (it.getInt(0) and Document.FLAG_DIR_SUPPORTS_CREATE) != 0)
            }
            val name = label(tree)
            val old = folder(device)
            resolver.takePersistableUriPermission(tree, write)
            preferences.edit().putString(device, tree.toString()).apply()
            releaseIfUnused(old)
            result.success(name)
        } catch (_: Exception) {
            result.error("permission", "所选目录不可写，请选择允许创建文件的目录", null)
        }
        return true
    }

    fun save(tree: Uri, name: String, source: File) {
        val root = DocumentsContract.buildDocumentUriUsingTree(tree, DocumentsContract.getTreeDocumentId(tree))
        val mime = MimeTypeMap.getSingleton().getMimeTypeFromExtension(File(name).extension.lowercase())
            ?: "application/octet-stream"
        val file = requireNotNull(DocumentsContract.createDocument(resolver, root, mime, name))
        try {
            requireNotNull(resolver.openOutputStream(file)).use { output ->
                source.inputStream().use { it.copyTo(output) }
            }
        } catch (e: Exception) {
            try { DocumentsContract.deleteDocument(resolver, file) } catch (_: Exception) {}
            throw e
        }
    }
}
