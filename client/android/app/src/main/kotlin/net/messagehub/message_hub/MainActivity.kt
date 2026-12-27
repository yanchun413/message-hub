package net.messagehub.message_hub

import android.content.ContentValues
import android.content.ClipData
import android.content.ClipboardManager
import android.content.Intent
import android.net.Uri
import android.provider.Settings
import androidx.core.content.FileProvider
import android.os.Build
import android.os.Environment
import android.provider.MediaStore
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File

class MainActivity : FlutterActivity() {
    private val sharing by lazy { PhoneSharing(this) }
    private val saves by lazy { SaveFolders(this) }

    @Deprecated("Flutter activity result bridge")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (!saves.onResult(requestCode, resultCode, data) && !sharing.onResult(requestCode, resultCode, data)) {
            super.onActivityResult(requestCode, resultCode, data)
        }
    }

    override fun configureFlutterEngine(engine: FlutterEngine) {
        super.configureFlutterEngine(engine)
        MethodChannel(engine.dartExecutor.binaryMessenger, "net.messagehub/sharing")
            .setMethodCallHandler(sharing::handle)
        MethodChannel(engine.dartExecutor.binaryMessenger, "net.messagehub/updates").setMethodCallHandler { call, result ->
            if (call.method != "install") {
                result.notImplemented()
                return@setMethodCallHandler
            }
            try {
                val file = File(requireNotNull(call.argument<String>("path"))).canonicalFile
                // "updates" is FileProvider's URI alias. The cache directory is message_hub_updates.
                val validLocation = file.parentFile == File(cacheDir, "message_hub_updates").canonicalFile
                if (!validLocation || !file.isFile || file.extension != "apk") {
                    return@setMethodCallHandler result.error("path", "找不到下载的更新包，请重新下载。", null)
                }
                @Suppress("DEPRECATION")
                val info = packageManager.getPackageArchiveInfo(file.path, 0)
                if (info == null || info.packageName != packageName) {
                    return@setMethodCallHandler result.error("package", "系统无法识别这个更新包，请重新下载。", null)
                }
                if (Build.VERSION.SDK_INT >= 26 && !packageManager.canRequestPackageInstalls()) {
                    startActivity(Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES, Uri.parse("package:$packageName")))
                    result.success(false)
                } else {
                    val uri = FileProvider.getUriForFile(this, "$packageName.updates", file)
                    startActivity(Intent(Intent.ACTION_VIEW).apply {
                        setDataAndType(uri, "application/vnd.android.package-archive")
                        clipData = ClipData.newRawUri("Message Hub", uri)
                        addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                    })
                    result.success(true)
                }
            } catch (_: SecurityException) {
                result.error("permission", "系统拒绝安装请求，请检查 Message Hub 的安装应用权限。", null)
            } catch (_: android.content.ActivityNotFoundException) {
                result.error("activity", "系统无法打开安装或授权界面，请用浏览器下载并覆盖安装。", null)
            } catch (_: Exception) {
                result.error("installer", "无法打开系统安装程序，请用浏览器下载并覆盖安装。", null)
            }
        }
        MethodChannel(engine.dartExecutor.binaryMessenger, "net.messagehub/files").setMethodCallHandler { call, result ->
            if (call.method == "copy") {
                try {
                    val file = File(requireNotNull(call.argument<String>("path"))).canonicalFile
                    check(file.isFile && file.path.startsWith(File(cacheDir, "mh-media").canonicalPath + "/"))
                    val uri = FileProvider.getUriForFile(this, "$packageName.updates", file)
                    val clipboard = getSystemService(CLIPBOARD_SERVICE) as ClipboardManager
                    clipboard.setPrimaryClip(ClipData.newUri(contentResolver, file.name, uri))
                    result.success(true)
                } catch (_: Exception) {
                    result.error("clipboard", "无法复制附件", null)
                }
                return@setMethodCallHandler
            }
            val device = call.argument<String>("device")
                ?: return@setMethodCallHandler result.error("device", "设备未初始化", null)
            val tree = saves.folder(device)
            when (call.method) {
                "currentFolder" -> return@setMethodCallHandler result.success(tree?.let(saves::label))
                "pickFolder" -> return@setMethodCallHandler saves.pick(device, result)
                "resetFolder" -> return@setMethodCallHandler saves.reset(device, result)
                "save" -> Unit
                else -> return@setMethodCallHandler result.notImplemented()
            }
            val name = File(call.argument<String>("name")!!).name
            val src = File(call.argument<String>("path")!!)
            Thread {
                try {
                    check(src.canonicalPath.startsWith(applicationInfo.dataDir + "/"))
                    if (tree != null) {
                        saves.save(tree, name, src)
                    } else if (Build.VERSION.SDK_INT >= 29) {
                        val meta = ContentValues().apply {
                            put(MediaStore.MediaColumns.DISPLAY_NAME, name)
                            put(MediaStore.MediaColumns.RELATIVE_PATH, "Download/Message Hub")
                            put(MediaStore.MediaColumns.IS_PENDING, 1)
                        }
                        val dst = contentResolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, meta)!!
                        try {
                            contentResolver.openOutputStream(dst)!!.use { out -> src.inputStream().use { it.copyTo(out) } }
                            meta.clear()
                            meta.put(MediaStore.MediaColumns.IS_PENDING, 0)
                            contentResolver.update(dst, meta, null, null)
                        } catch (e: Exception) {
                            contentResolver.delete(dst,null,null)
                            throw e
                        }
                    } else {
                        src.copyTo(File(getExternalFilesDir(Environment.DIRECTORY_DOWNLOADS),name))
                    }
                    val label = tree?.let(saves::label) ?: if (Build.VERSION.SDK_INT >= 29) "下载 / Message Hub" else "应用专属下载目录"
                    runOnUiThread { result.success(label) }
                } catch (e: Exception) {
                    runOnUiThread { result.error("save","保存失败，请检查剩余空间或重新选择存储目录",null) }
                }
            }.start()
        }
    }
}
