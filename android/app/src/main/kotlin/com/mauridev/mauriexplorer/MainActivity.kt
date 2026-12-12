package com.mauridev.mauriexplorer
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.os.StatFs
import android.provider.Settings
import androidx.core.content.FileProvider
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
class MainActivity: FlutterActivity() {
  override fun configureFlutterEngine(engine: FlutterEngine) {
    super.configureFlutterEngine(engine)
    MethodChannel(engine.dartExecutor.binaryMessenger, "mauriexplorer/native").setMethodCallHandler { call, result ->
      when (call.method) {
        "hasAllFiles" -> result.success(if (Build.VERSION.SDK_INT>=30) Environment.isExternalStorageManager() else true)
        "requestAllFiles" -> { if (Build.VERSION.SDK_INT>=30) {
            try { startActivity(Intent(Settings.ACTION_MANAGE_APP_ALL_FILES_ACCESS_PERMISSION,
              Uri.parse("package:$packageName"))) }
            catch(e: Exception) { startActivity(Intent(Settings.ACTION_MANAGE_ALL_FILES_ACCESS_PERMISSION)) } }
          result.success(null) }
        "storageInfo" -> { // Espacio real del volumen vía StatFs (anillo % de la home)
          val path = call.argument<String>("path") ?: Environment.getExternalStorageDirectory().absolutePath
          try { val fs = StatFs(path)
            val total = fs.totalBytes; val available = fs.availableBytes
            result.success(mapOf("totalBytes" to total, "availableBytes" to available,
              "usedBytes" to (total - available), "path" to path))
          } catch(e: Exception) { result.success(mapOf("totalBytes" to 0L,
            "availableBytes" to 0L, "usedBytes" to 0L, "path" to path)) } }
        "volumes" -> { val v = mutableListOf("/storage/emulated/0")
          File("/storage").listFiles()?.forEach { if (it.isDirectory && it.name!="emulated" && it.name!="self") v.add(it.absolutePath) }
          result.success(v) }
        "installApk" -> { val f = File(call.argument<String>("path")!!)
          val uri = FileProvider.getUriForFile(this, "$packageName.fileprovider", f)
          startActivity(Intent(Intent.ACTION_VIEW).setDataAndType(uri, "application/vnd.android.package-archive")
            .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_ACTIVITY_NEW_TASK))
          result.success(null) }
        "openWith" -> { val f = File(call.argument<String>("path")!!)
          val uri = FileProvider.getUriForFile(this, "$packageName.fileprovider", f)
          try { startActivity(Intent(Intent.ACTION_VIEW).setDataAndType(uri, call.argument<String>("mime") ?: "*/*")
            .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_ACTIVITY_NEW_TASK)) } catch(e: Exception) {}
          result.success(null) }
        "apkInfo" -> { val p = call.argument<String>("path")!!
          val info = packageManager.getPackageArchiveInfo(p, android.content.pm.PackageManager.GET_PERMISSIONS)
          result.success(mapOf("label" to (info?.applicationInfo?.loadLabel(packageManager)?.toString() ?: File(p).name),
            "package" to (info?.packageName ?: "-"), "versionName" to (info?.versionName ?: "-"),
            "versionCode" to (info?.longVersionCode ?: 0).toString(),
            "permissions" to (info?.requestedPermissions?.toList() ?: emptyList<String>()))) }
        "sharedFiles" -> { val out = mutableListOf<String>()
          intent?.let { i ->
            (i.getParcelableExtra<Uri>(Intent.EXTRA_STREAM))?.let { out.add(it.toString()) }
            i.getParcelableArrayListExtra<Uri>(Intent.EXTRA_STREAM)?.forEach { out.add(it.toString()) } }
          result.success(out) }
        else -> result.notImplemented()
      }
    }
  }
}
