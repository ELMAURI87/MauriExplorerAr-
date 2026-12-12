package com.mauridev.mauriexplorer
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.os.StatFs
import android.provider.Settings
import android.provider.MediaStore
import android.Manifest
import android.content.pm.PackageManager
import android.os.Handler
import android.os.PowerManager
import android.os.Looper
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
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

        // BIBLIOTECA (v2.0.1): rutas reales vía MediaStore, ordenadas por
        // fecha descendente. Antes la biblioteca escaneaba recursivamente
        // todo /storage/emulated/0 desde Dart: lentísimo y un error de
        // permisos en Android/data abortaba el listado (quedaba vacío).
        "mediaFiles" -> {
          val kind = call.argument<String>("kind") ?: "recent"
          val limit = (call.argument<Int>("limit") ?: 800).coerceIn(1, 3000)
          Thread {
            val out = try { queryMedia(kind, limit) } catch (e: Exception) { emptyList() }
            Handler(Looper.getMainLooper()).post { result.success(out) }
          }.start()
        }
        "requestMediaPermissions" -> {
          val perms = if (Build.VERSION.SDK_INT >= 33) arrayOf(
              Manifest.permission.READ_MEDIA_IMAGES,
              Manifest.permission.READ_MEDIA_VIDEO,
              Manifest.permission.READ_MEDIA_AUDIO)
            else arrayOf(Manifest.permission.READ_EXTERNAL_STORAGE)
          val missing = perms.filter {
            checkSelfPermission(it) != PackageManager.PERMISSION_GRANTED }
          if (missing.isNotEmpty())
            ActivityCompat.requestPermissions(this, missing.toTypedArray(), 4812)
          result.success(missing.isEmpty())
        }
        // Segundo plano (v2.0.5): servicio en primer plano con
        // notificación persistente mientras un servidor está encendido.
        "startKeepAlive" -> {
          if (Build.VERSION.SDK_INT >= 33 &&
              checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) !=
                PackageManager.PERMISSION_GRANTED) {
            ActivityCompat.requestPermissions(this,
              arrayOf(Manifest.permission.POST_NOTIFICATIONS), 4813)
          }
          try {
            ContextCompat.startForegroundService(this,
              Intent(this, KeepAliveService::class.java))
            result.success(true)
          } catch (e: Exception) { result.success(false) }
        }
        "stopKeepAlive" -> {
          try { stopService(Intent(this, KeepAliveService::class.java)) }
          catch (_: Exception) {}
          result.success(null)
        }
        "isIgnoringBatteryOptimizations" -> {
          val pm = getSystemService(Context.POWER_SERVICE) as PowerManager
          result.success(pm.isIgnoringBatteryOptimizations(packageName))
        }
        "requestIgnoreBatteryOptimizations" -> {
          val pm = getSystemService(Context.POWER_SERVICE) as PowerManager
          if (pm.isIgnoringBatteryOptimizations(packageName)) {
            result.success(true)
          } else {
            try {
              startActivity(Intent(
                Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS,
                Uri.parse("package:$packageName")))
            } catch (e: Exception) {
              try { startActivity(Intent(
                Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS)) }
              catch (_: Exception) {}
            }
            result.success(false)
          }
        }
        "sharedFiles" -> { val out = mutableListOf<String>()
          intent?.let { i ->
            (i.getParcelableExtra<Uri>(Intent.EXTRA_STREAM))?.let { out.add(it.toString()) }
            i.getParcelableArrayListExtra<Uri>(Intent.EXTRA_STREAM)?.forEach { out.add(it.toString()) } }
          result.success(out) }
        else -> result.notImplemented()
      }
    }
  }

  // Consulta MediaStore por tipo. Devuelve mapas {path,size,modified(ms)}.
  private fun queryMedia(kind: String, limit: Int): List<Map<String, Any>> {
    val exts: List<String> = when (kind) {
      "documents" -> listOf("pdf","txt","md","doc","docx","xls","xlsx","ppt","pptx","json","xml","csv","odt","rtf","epub")
      "apk" -> listOf("apk")
      "compressed" -> listOf("zip","rar","7z","tar","gz","bz2","xz")
      else -> emptyList()
    }
    val uri = when (kind) {
      "images" -> MediaStore.Images.Media.EXTERNAL_CONTENT_URI
      "video" -> MediaStore.Video.Media.EXTERNAL_CONTENT_URI
      "audio" -> MediaStore.Audio.Media.EXTERNAL_CONTENT_URI
      else -> MediaStore.Files.getContentUri("external")
    }
    val projection = if (Build.VERSION.SDK_INT >= 29) arrayOf(
        MediaStore.MediaColumns.DATA,
        MediaStore.MediaColumns.DISPLAY_NAME,
        MediaStore.MediaColumns.RELATIVE_PATH,
        MediaStore.MediaColumns.SIZE,
        MediaStore.MediaColumns.DATE_MODIFIED)
      else arrayOf(
        MediaStore.MediaColumns.DATA,
        MediaStore.MediaColumns.DISPLAY_NAME,
        MediaStore.MediaColumns.SIZE,
        MediaStore.MediaColumns.DATE_MODIFIED)
    var selection: String? = null
    var args: Array<String>? = null
    if (exts.isNotEmpty()) {
      selection = exts.joinToString(" OR ") {
        "${MediaStore.MediaColumns.DATA} LIKE ?" }
      args = exts.map { "%.$it" }.toTypedArray()
    } else if (kind == "recent") {
      // Últimos archivos reales: con tamaño y tipo conocido, sin carpetas.
      selection = "${MediaStore.MediaColumns.SIZE} > 0 AND " +
        "${MediaStore.MediaColumns.MIME_TYPE} IS NOT NULL"
    }
    val sort = "${MediaStore.MediaColumns.DATE_MODIFIED} DESC"
    val out = mutableListOf<Map<String, Any>>()
    val seen = HashSet<String>()
    contentResolver.query(uri, projection, selection, args, sort)?.use { c ->
      val iData = c.getColumnIndex(MediaStore.MediaColumns.DATA)
      val iName = c.getColumnIndex(MediaStore.MediaColumns.DISPLAY_NAME)
      val iRel = if (Build.VERSION.SDK_INT >= 29) c.getColumnIndex(MediaStore.MediaColumns.RELATIVE_PATH) else -1
      val iSize = c.getColumnIndex(MediaStore.MediaColumns.SIZE)
      val iDate = c.getColumnIndex(MediaStore.MediaColumns.DATE_MODIFIED)
      while (c.moveToNext() && out.size < limit) {
        var path = if (iData >= 0) c.getString(iData) else null
        if (path.isNullOrEmpty()) {
          val name = if (iName >= 0) c.getString(iName) else null
          val rel = if (iRel >= 0) c.getString(iRel) else null
          if (!name.isNullOrEmpty() && !rel.isNullOrEmpty())
            path = "/storage/emulated/0/" + rel.trim('/') + "/" + name
        }
        if (path.isNullOrEmpty() || !seen.add(path)) continue
        // Saltar papelera/cachés de la propia app y miniaturas.
        if (path.contains("/.MauriExplorerAr/") || path.contains("/.thumbnails/")) continue
        val f = File(path)
        if (!f.isFile) continue
        out.add(mapOf(
          "path" to path,
          "size" to (if (iSize >= 0) c.getLong(iSize) else f.length()),
          "modified" to ((if (iDate >= 0) c.getLong(iDate) else 0L) * 1000L)))
      }
    }
    return out
  }
}
