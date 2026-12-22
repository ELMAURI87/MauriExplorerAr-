package com.mauridev.mauriexplorer
import android.app.Activity
import android.content.ClipData
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.hardware.usb.UsbConstants
import android.hardware.usb.UsbManager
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
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import android.content.BroadcastReceiver
import android.content.IntentFilter
import android.net.wifi.WifiManager
import android.os.storage.StorageManager
import android.os.storage.StorageVolume
import java.io.File
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.pdf.PdfRenderer
import android.media.MediaMetadataRetriever
import android.media.ThumbnailUtils
import android.os.CancellationSignal
import android.os.ParcelFileDescriptor
import android.util.Size
import java.io.ByteArrayOutputStream
import java.security.MessageDigest
import java.util.concurrent.Executor
import java.util.zip.ZipFile
import java.lang.ref.WeakReference

/// Puente nativo registrado UNA vez sobre el motor en caché desde
/// MauriApplication (v2.0.19). Antes los canales se registraban en
/// MainActivity.configureFlutterEngine: al cerrar la app (deslizar
/// fuera de recientes) la actividad moría, el motor se destruía y el
/// servidor explorable dejaba de responder aunque el servicio en
/// primer plano siguiera vivo. Ahora el motor sobrevive a la
/// actividad y estos canales funcionan también sin pantalla.
/// Creado por Mauricio Flores.
object NativeBridge {
  lateinit var appContext: Context
  private var activityRef: WeakReference<Activity>? = null
  var currentIntent: Intent? = null
  /// Canal servicio -> Dart para detener el servidor desde la notificación.
  var serverControl: MethodChannel? = null
  /// Canal nativo -> Dart de la vigilancia de WhatsApp (v2.0.26):
  /// abrir el diálogo de guardar y aplicar «Dejar donde está».
  var waControl: MethodChannel? = null
  /// Petición de apertura al tocar la notificación de WhatsApp
  /// (v2.0.27): se guarda aquí con secuencia y Dart la recoge
  /// (pull). Antes solo se empujaba por el canal en onNewIntent y
  /// se comprobaba una vez en el arranque: con la actividad
  /// destruida, tocar el aviso recreaba la actividad por onCreate
  /// y nadie consumía el extra — la app se abría sin diálogo.
  private var waOpenSeq = 0
  private var waOpenConsumedSeq = 0
  private var waOpenPath: String? = null

  fun recordWaOpen(path: String?) {
    waOpenSeq++
    waOpenPath = path
    waControl?.invokeMethod("waOpen", null)
  }

  fun takeWaOpenRequest(): Map<String, Any?>? {
    if (waOpenSeq <= waOpenConsumedSeq) return null
    waOpenConsumedSeq = waOpenSeq
    return mapOf("seq" to waOpenSeq, "path" to waOpenPath)
  }
  /// Canal nativo -> Dart de apertura desde otra app (v2.0.28):
  /// avisa de que hay una petición VIEW/SEND que recoger.
  var incomingControl: MethodChannel? = null
  /// Petición de apertura desde otra app (v2.0.28): Mauricio toca
  /// un PDF en WhatsApp, elige MauriExplorerAr en el menú «Abrir
  /// con» y la app debe abrirlo en su visor con «Guardar en…».
  /// Igual que waOpen (v2.0.27): se guarda con secuencia y Dart
  /// la recoge (pull) al arrancar, al volver a primer plano y
  /// cuando el canal avisa, para que ninguna apertura se pierda
  /// con la actividad destruida o el canal sin oyente.
  @Volatile private var incomingSeq = 0
  @Volatile private var incomingConsumedSeq = 0
  @Volatile private var incomingRequest: Map<String, Any?>? = null

  fun recordIncomingIntent(intent: Intent) {
    val action = intent.action ?: return
    if (action != Intent.ACTION_VIEW &&
        action != Intent.ACTION_SEND &&
        action != Intent.ACTION_SEND_MULTIPLE) return
    val uris = mutableListOf<Uri>()
    try {
      if (action == Intent.ACTION_VIEW) intent.data?.let { uris.add(it) }
      @Suppress("DEPRECATION")
      intent.getParcelableExtra<Uri>(Intent.EXTRA_STREAM)?.let { uris.add(it) }
      @Suppress("DEPRECATION")
      intent.getParcelableArrayListExtra<Uri>(Intent.EXTRA_STREAM)
        ?.forEach { uris.add(it) }
    } catch (_: Exception) {}
    if (uris.isEmpty()) return
    val isView = action == Intent.ACTION_VIEW
    val mimeHint = intent.type
    // La copia se hace en segundo plano (un PDF grande no debe
    // congelar la apertura) y por streaming, sin cargar el
    // archivo entero en memoria.
    Thread {
      val items = mutableListOf<Map<String, Any?>>()
      for (uri in uris) {
        try { copyIncoming(uri, isView, mimeHint)?.let { items.add(it) } }
        catch (_: Exception) {}
      }
      incomingSeq++
      incomingRequest = if (items.isEmpty()) {
        // v2.0.30: si la copia entrante falla (p. ej. un APK de
        // una tercera app cuyo Uri ya no se puede leer), se avisa
        // con un error visible en vez de abrir la app en blanco
        // o sin hacer nada.
        mapOf(
          "seq" to incomingSeq,
          "action" to if (isView) "view" else "send",
          "items" to items,
          "error" to "No se pudo leer el archivo que llegó desde la otra app. Vuelve a abrirlo desde esa app o guárdalo primero en Descargas.")
      } else {
        mapOf(
          "seq" to incomingSeq,
          "action" to if (isView) "view" else "send",
          "items" to items)
      }
      Handler(Looper.getMainLooper()).post {
        incomingControl?.invokeMethod("incomingOpen", null)
      }
    }.start()
  }

  fun takeIncomingOpen(): Map<String, Any?>? {
    if (incomingSeq <= incomingConsumedSeq) return null
    incomingConsumedSeq = incomingSeq
    return incomingRequest
  }

  private fun incomingExtForMime(mime: String?): String? = when (mime) {
    "application/pdf" -> "pdf"
    "image/jpeg" -> "jpg"
    "image/png" -> "png"
    "image/gif" -> "gif"
    "image/webp" -> "webp"
    "video/mp4" -> "mp4"
    "audio/mpeg" -> "mp3"
    "audio/ogg" -> "ogg"
    "text/plain" -> "txt"
    "application/zip" -> "zip"
    "application/vnd.android.package-archive" -> "apk"
    else -> null
  }

  /// Copia un Uri entrante a una ruta real legible por la app:
  /// VIEW va a la caché de «abiertos» (solo se está viendo; el
  /// original queda intacto en WhatsApp y «Guardar en…» hace la
  /// copia definitiva donde Mauricio elija); SEND va a
  /// Descargas/MauriExplorerAr/Recibidos, como siempre.
  /// Devuelve {path, name, mime, size} o null si no se pudo leer.
  private fun copyIncoming(uri: Uri, isView: Boolean,
      mimeHint: String?): Map<String, Any?>? {
    var name = "archivo"
    var mime = try { appContext.contentResolver.getType(uri) } catch (_: Exception) { null }
    if (mime.isNullOrBlank()) mime = mimeHint
    try {
      appContext.contentResolver.query(uri, null, null, null, null)?.use { c ->
        val idx = c.getColumnIndex(android.provider.OpenableColumns.DISPLAY_NAME)
        if (idx >= 0 && c.moveToFirst()) c.getString(idx)?.let { name = it }
      }
    } catch (_: Exception) {}
    if (name == "archivo") {
      uri.lastPathSegment?.substringAfterLast('/')?.let {
        if (it.isNotBlank()) name = it }
    }
    name = name.replace(Regex("[/\\\\]"), "_").trim()
    if (name.isEmpty() || name == "." || name == "..") name = "archivo"
    if (!name.contains('.')) {
      incomingExtForMime(mime)?.let { name = "$name.$it" }
    }
    val dir = if (isView) File(appContext.cacheDir, "abiertos").apply { mkdirs() }
      else File(Environment.getExternalStorageDirectory(),
        "Download/MauriExplorerAr/Recibidos").apply { mkdirs() }
    var dest = File(dir, name)
    var n = 1
    while (dest.exists()) {
      val dot = name.lastIndexOf('.')
      dest = if (dot > 0) File(dir, "${name.substring(0, dot)} ($n)${name.substring(dot)}")
             else File(dir, "$name ($n)")
      n++
    }
    val input = if (uri.scheme == "file") {
      val src = File(uri.path ?: return null)
      if (!src.isFile) return null
      src.inputStream()
    } else {
      appContext.contentResolver.openInputStream(uri) ?: return null
    }
    input.use { i ->
      dest.outputStream().use { o -> i.copyTo(o, 64 * 1024) }
    }
    if (!dest.isFile) return null
    return mapOf(
      "path" to dest.absolutePath,
      "name" to name,
      "mime" to mime,
      "size" to dest.length())
  }
  private var multicastLock: WifiManager.MulticastLock? = null

  fun attachActivity(a: Activity) { activityRef = WeakReference(a) }
  fun detachActivity(a: Activity) {
    if (activityRef?.get() === a) activityRef = null
  }
  fun activity(): Activity? = activityRef?.get()

  private fun mainExecutor(): Executor = Executor { r ->
    Handler(Looper.getMainLooper()).post(r)
  }

  private fun startActivityCompat(intent: Intent) {
    val a = activity()
    if (a != null) a.startActivity(intent)
    else appContext.startActivity(
      intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
  }

  fun register(context: Context, engine: FlutterEngine) {
    appContext = context.applicationContext
    serverControl = MethodChannel(
      engine.dartExecutor.binaryMessenger, "mauriexplorer/server_control")
    waControl = MethodChannel(
      engine.dartExecutor.binaryMessenger, "mauriexplorer/wa_control")
    incomingControl = MethodChannel(
      engine.dartExecutor.binaryMessenger, "mauriexplorer/incoming_control")
    registerChannels(engine)
  }

  // ── Volúmenes extraíbles y USB OTG (v2.0.18; rehecho v2.0.30) ──────
  // Regresión 2026-12-22: con una USB en el puerto C, LOCAL decía
  // «Sin unidad externa». Causas: se saltaban volúmenes sin
  // directory y el escaneo de /storage solo corría si la lista
  // estaba vacía (con el interno presente, la USB montada en
  // /storage/XXXX-XXXX nunca se añadía); Dart además escondía lo
  // no montado. Ahora se fusionan siempre tres fuentes —
  // StorageManager (ruta derivada del uuid si falta directory),
  // escaneo de /storage y UsbManager (dispositivo en el puerto
  // aunque Android no monte su almacenamiento) — y Dart distingue
  // sin USB / montada / detectada no montada. La fusión y la
  // clasificación viven también en Dart (domain/volumes.dart)
  // con tests; aquí se entregan las fuentes ya fusionadas igual.
  private var volumeSink: EventChannel.EventSink? = null
  private var volumeCallback: StorageManager.StorageVolumeCallback? = null
  private var mediaReceiver: BroadcastReceiver? = null
  private var usbReceiver: BroadcastReceiver? = null

  private fun volumeDir(v: StorageVolume): File? =
    if (Build.VERSION.SDK_INT >= 30) v.directory else null

  private fun volumeUuid(v: StorageVolume): String? =
    try { v.uuid?.trim()?.ifEmpty { null } } catch (e: Exception) { null }

  private fun statBytes(path: String): Pair<Long, Long> {
    if (path.isEmpty()) return 0L to 0L
    return try {
      val fs = StatFs(path)
      fs.totalBytes to fs.availableBytes
    } catch (e: Exception) { 0L to 0L }
  }

  private fun isMountedState(state: String) =
    state == Environment.MEDIA_MOUNTED || state == Environment.MEDIA_MOUNTED_READ_ONLY

  /// Foto completa: volúmenes fusionados + dispositivos USB del
  /// puerto. Nunca se descarta un volumen por no tener directory
  /// ni por no estar montado: eso es justo lo que hay que enseñar.
  private fun storageSnapshotInfo(): Map<String, Any?> {
    val primaryPath = Environment.getExternalStorageDirectory().absolutePath
    val merged = mutableListOf<MutableMap<String, Any?>>()

    fun sameVolume(a: Map<String, Any?>, b: Map<String, Any?>): Boolean {
      val aUuid = a["uuid"] as String?
      val bUuid = b["uuid"] as String?
      if (!aUuid.isNullOrEmpty() && !bUuid.isNullOrEmpty() &&
          aUuid.equals(bUuid, ignoreCase = true)) return true
      val aPath = a["path"] as String? ?: ""
      val bPath = b["path"] as String? ?: ""
      if (aPath.isNotEmpty() && aPath == bPath) return true
      if (!aUuid.isNullOrEmpty() && bPath == "/storage/$aUuid") return true
      if (!bUuid.isNullOrEmpty() && aPath == "/storage/$bUuid") return true
      return false
    }

    fun addVolume(v: MutableMap<String, Any?>) {
      // Ruta derivada del uuid cuando Android no expone directory.
      val uuid = v["uuid"] as String?
      if ((v["path"] as String? ?: "").isEmpty() && !uuid.isNullOrEmpty()) {
        v["path"] = "/storage/$uuid"
      }
      if (v["path"] == primaryPath) {
        v["primary"] = true
        v["removable"] = false
      }
      val existing = merged.firstOrNull { sameVolume(it, v) }
      if (existing == null) {
        merged.add(v)
        return
      }
      val primary = (existing["primary"] as Boolean) || (v["primary"] as Boolean)
      if ((existing["path"] as String? ?: "").isEmpty()) existing["path"] = v["path"]
      val existingName = existing["name"] as String? ?: ""
      val newName = v["name"] as String? ?: ""
      if (existing["source"] != "storageManager" && newName.isNotEmpty()) {
        existing["name"] = newName
      } else if (existingName.isEmpty() && newName.isNotEmpty()) {
        existing["name"] = newName
      }
      existing["primary"] = primary
      existing["removable"] = if (primary) false
        else (existing["removable"] as Boolean) || (v["removable"] as Boolean)
      val existingState = existing["state"] as String? ?: ""
      if (existingState.isEmpty() || existingState == "unknown") {
        existing["state"] = v["state"]
      }
      if ((existing["totalBytes"] as Long) <= 0L) existing["totalBytes"] = v["totalBytes"]
      if ((existing["availableBytes"] as Long) <= 0L) {
        existing["availableBytes"] = v["availableBytes"]
      }
      if (existing["uuid"] == null) existing["uuid"] = v["uuid"]
      if (existing["source"] != v["source"]) existing["source"] = "merged"
    }

    // Fuente 1: StorageManager, incluidos volúmenes sin directory
    // y sin montar (NTFS no compatible, checking, unsupported…).
    try {
      val sm = appContext.getSystemService(Context.STORAGE_SERVICE) as StorageManager
      for (v in sm.storageVolumes) {
        val dir = volumeDir(v)
        val uuid = volumeUuid(v)
        val path = dir?.absolutePath ?: uuid?.let { "/storage/$it" } ?: ""
        val state = when {
          Build.VERSION.SDK_INT >= 29 -> v.state
          dir != null -> Environment.getExternalStorageState(dir)
          else -> "unknown"
        }
        val (total, avail) = if (isMountedState(state)) statBytes(path) else 0L to 0L
        addVolume(mutableMapOf(
          "path" to path,
          "name" to (v.getDescription(appContext)
            ?: uuid ?: path.split("/").lastOrNull() ?: "Unidad externa"),
          "removable" to v.isRemovable,
          "primary" to v.isPrimary,
          "state" to state,
          "totalBytes" to total,
          "availableBytes" to avail,
          "uuid" to uuid,
          "source" to "storageManager"))
      }
    } catch (e: Exception) {}

    // Fuente 2: escaneo de /storage SIEMPRE (antes solo si la
    // lista estaba vacía y la USB se perdía tras el interno).
    // emulated/self quedan fuera: el interno no se duplica ni se
    // marca externo.
    try {
      File("/storage").listFiles()?.forEach { dir ->
        if (!dir.isDirectory) return@forEach
        if (dir.name == "emulated" || dir.name == "self") return@forEach
        if (dir.absolutePath == primaryPath) return@forEach
        val state = try { Environment.getExternalStorageState(dir) }
          catch (e: Exception) { "unknown" }
        val (total, avail) = if (isMountedState(state)) statBytes(dir.absolutePath)
          else 0L to 0L
        addVolume(mutableMapOf(
          "path" to dir.absolutePath,
          "name" to dir.name,
          "removable" to true,
          "primary" to false,
          "state" to state,
          "totalBytes" to total,
          "availableBytes" to avail,
          "uuid" to if (dir.name.contains("-")) dir.name else null,
          "source" to "storageScan"))
      }
    } catch (e: Exception) {}

    // El interno siempre presente, aunque StorageManager falle.
    if (merged.none { it["primary"] == true }) {
      val (total, avail) = statBytes(primaryPath)
      merged.add(0, mutableMapOf(
        "path" to primaryPath, "name" to "Interno", "removable" to false,
        "primary" to true, "state" to Environment.MEDIA_MOUNTED,
        "totalBytes" to total, "availableBytes" to avail,
        "uuid" to null, "source" to "storageManager"))
    }
    merged.sortWith(compareBy(
      { if (it["primary"] == true) 0 else 1 },
      { if (isMountedState(it["state"] as String? ?: "")) 0 else 1 },
      { (it["name"] as String? ?: "").lowercase() }))

    // Fuente 3: dispositivos USB en el puerto (UsbManager). Un
    // pendrive NTFS que Android no monta sigue viéndose aquí, y
    // la UI lo enseña como detectado no montado en vez de negar
    // que haya nada conectado.
    val usbDevices = mutableListOf<Map<String, Any?>>()
    try {
      val um = appContext.getSystemService(Context.USB_SERVICE) as UsbManager
      for (device in um.deviceList.values) {
        var isStorage = device.deviceClass == UsbConstants.USB_CLASS_MASS_STORAGE
        if (!isStorage) {
          for (i in 0 until device.interfaceCount) {
            if (device.getInterface(i).interfaceClass ==
                UsbConstants.USB_CLASS_MASS_STORAGE) {
              isStorage = true
              break
            }
          }
        }
        val name = listOfNotNull(
            try { device.productName } catch (e: Exception) { null },
            try { device.manufacturerName } catch (e: Exception) { null })
          .firstOrNull { it.isNotBlank() } ?: "Dispositivo USB"
        usbDevices.add(mapOf(
          "id" to device.deviceName,
          "name" to name,
          "vendorId" to device.vendorId,
          "productId" to device.productId,
          "isStorage" to isStorage))
      }
    } catch (e: Exception) {}

    return mapOf("volumes" to merged, "usbDevices" to usbDevices)
  }

  @Suppress("UNCHECKED_CAST")
  private fun storageVolumesInfo(): List<Map<String, Any?>> =
    storageSnapshotInfo()["volumes"] as List<Map<String, Any?>>

  private fun pushVolumes() {
    val sink = volumeSink ?: return
    Handler(Looper.getMainLooper()).post { sink.success(storageSnapshotInfo()) }
  }

  /// Al conectar una USB, Android puede tardar unos segundos en
  /// montarla: se avisa al momento (detectada) y se reintenta
  /// para enseñarla ya montada sin que Mauricio reinicie nada.
  private fun pushVolumesSoon() {
    pushVolumes()
    val handler = Handler(Looper.getMainLooper())
    handler.postDelayed({ pushVolumes() }, 1500)
    handler.postDelayed({ pushVolumes() }, 4000)
  }

  private fun registerVolumeWatchers() {
    if (Build.VERSION.SDK_INT >= 30 && volumeCallback == null) {
      try {
        val sm = appContext.getSystemService(Context.STORAGE_SERVICE) as StorageManager
        val cb = object : StorageManager.StorageVolumeCallback() {
          override fun onStateChanged(volume: StorageVolume) { pushVolumesSoon() }
        }
        volumeCallback = cb
        sm.registerStorageVolumeCallback(mainExecutor(), cb)
      } catch (e: Exception) {}
    }
    if (mediaReceiver == null) {
      val r = object : BroadcastReceiver() {
        override fun onReceive(context: Context?, intent: Intent?) { pushVolumesSoon() }
      }
      mediaReceiver = r
      val f = IntentFilter().apply {
        addAction(Intent.ACTION_MEDIA_MOUNTED)
        addAction(Intent.ACTION_MEDIA_UNMOUNTED)
        addAction(Intent.ACTION_MEDIA_EJECT)
        addAction(Intent.ACTION_MEDIA_REMOVED)
        // Ciclo completo conectar → desconectar → conectar otra:
        // también comprobación, retirada brusca y sin sistema de
        // archivos, para limpiar la capacidad de la USB anterior.
        addAction("android.intent.action.MEDIA_CHECKING")
        addAction("android.intent.action.MEDIA_BAD_REMOVAL")
        addAction("android.intent.action.MEDIA_NOFS")
        addAction("android.intent.action.MEDIA_UNMOUNTABLE")
        addDataScheme("file")
      }
      // Broadcasts protegidos: solo el sistema puede enviarlos.
      // EXPORTED garantiza que lleguen en todos los OEM (con
      // NOT_EXPORTED algunos se los comían y la tarjeta conservaba
      // la capacidad de la USB anterior, síntoma 2026-12-22).
      ContextCompat.registerReceiver(appContext, r, f, ContextCompat.RECEIVER_EXPORTED)
    }
    if (usbReceiver == null) {
      val r = object : BroadcastReceiver() {
        override fun onReceive(context: Context?, intent: Intent?) { pushVolumesSoon() }
      }
      usbReceiver = r
      val f = IntentFilter().apply {
        addAction(UsbManager.ACTION_USB_DEVICE_ATTACHED)
        addAction(UsbManager.ACTION_USB_DEVICE_DETACHED)
      }
      ContextCompat.registerReceiver(appContext, r, f, ContextCompat.RECEIVER_EXPORTED)
    }
  }

  fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
    if (requestCode == 4814 && resultCode == Activity.RESULT_OK) {
      val uri = data?.data
      if (uri != null) {
        try {
          appContext.contentResolver.takePersistableUriPermission(uri,
            Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION)
          appContext.getSharedPreferences("volumes", Context.MODE_PRIVATE).edit()
            .putString(uri.toString(), uri.toString()).apply()
        } catch (e: Exception) {}
      }
      pushVolumes()
    }
  }

  /// Instala un APK con el instalador del sistema (v2.0.30).
  ///
  /// Antes se lanzaba un ACTION_VIEW genérico y, como el
  /// manifiesto registra VIEW para APK desde v2.0.28, si
  /// MauriExplorerAr quedaba como predeterminada «Instalar» se
  /// resolvía de vuelta a la propia app (bucle) y al repetir la
  /// apertura la pantalla quedaba blanca. Ahora se resuelven los
  /// candidatos, se excluye siempre el paquete propio, se
  /// prefiere el instalador conocido del sistema/OEM y, si hay
  /// varios sin instalador claro, selector excluyendo la propia
  /// app. Sin instalador o sin permiso de orígenes desconocidos
  /// se devuelve un resultado legible en español para que la UI
  /// lo enseñe (nunca blanco silencioso). La misma decisión vive
  /// en Dart (domain/apk_install.dart) con tests.
  private fun installApk(path: String): Map<String, Any?> {
    val f = File(path)
    if (!f.isFile) {
      return mapOf("ok" to false, "code" to "missing",
        "message" to "Ese APK ya no está en esa ruta. Vuelve a abrirlo desde su carpeta o desde Descargas.")
    }
    if (Build.VERSION.SDK_INT >= 26 &&
        !appContext.packageManager.canRequestPackageInstalls()) {
      return mapOf("ok" to false, "code" to "needsPermission",
        "message" to "Android aún no permite que MauriExplorerAr instale aplicaciones. Activa «Permitir desde esta fuente» en los ajustes y vuelve: el visor seguirá aquí y podrás pulsar Instalar otra vez.")
    }
    val uri = try {
      FileProvider.getUriForFile(
        appContext, "${appContext.packageName}.fileprovider", f)
    } catch (e: Exception) {
      return mapOf("ok" to false, "code" to "error",
        "message" to "No se pudo preparar el APK para instalarlo. Guarda una copia en Descargas e inténtalo desde ahí.")
    }
    val intent = Intent(Intent.ACTION_VIEW).apply {
      setDataAndType(uri, "application/vnd.android.package-archive")
      addCategory(Intent.CATEGORY_DEFAULT)
      addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
      clipData = ClipData.newUri(appContext.contentResolver, f.name, uri)
    }
    val candidates = try {
      @Suppress("DEPRECATION")
      appContext.packageManager
        .queryIntentActivities(intent, PackageManager.MATCH_ALL)
        .map { it.activityInfo.packageName }
        .filter { it != appContext.packageName }
        .distinct()
    } catch (e: Exception) { emptyList() }
    val knownInstallers = listOf(
      "com.google.android.packageinstaller",
      "com.android.packageinstaller",
      "com.miui.packageinstaller",
      "com.samsung.android.packageinstaller",
      "com.huawei.appmarket",
      "com.coloros.packageinstaller",
      "com.oppo.packageinstaller",
      "com.vivo.packageinstaller",
      "com.oneplus.packageinstaller")
    val chosen = knownInstallers.firstOrNull { candidates.contains(it) }
      ?: candidates.singleOrNull()
    if (candidates.isEmpty()) {
      return mapOf("ok" to false, "code" to "noInstaller",
        "message" to "No se encontró el instalador del sistema para este APK. Guarda una copia en Descargas y ábrela con Archivos de Android para instalarla.")
    }
    val launch: Intent = if (chosen != null) {
      Intent(intent).setPackage(chosen)
    } else {
      // Selector sin la propia app: aunque MauriExplorerAr sea la
      // predeterminada para APK, no puede elegirse a sí misma.
      Intent.createChooser(intent, "Instalar con…").apply {
        putExtra(Intent.EXTRA_EXCLUDE_COMPONENTS, arrayOf(
          ComponentName(appContext.packageName,
            "com.mauridev.mauriexplorer.MainActivity")))
        addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        clipData = ClipData.newUri(appContext.contentResolver, f.name, uri)
      }
    }
    return try {
      val a = activity()
      if (a != null) {
        // En la misma tarea: al cancelar o terminar en el
        // instalador se vuelve al visor, sin superficie blanca.
        a.startActivity(launch)
      } else {
        appContext.startActivity(
          launch.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
      }
      mapOf("ok" to true, "code" to "launched",
        "message" to "Instalador del sistema abierto. Al terminar o cancelar volverás a MauriExplorerAr.")
    } catch (e: Exception) {
      mapOf("ok" to false, "code" to "error",
        "message" to "No se pudo abrir el instalador del sistema. Guarda una copia en Descargas y ábrela con Archivos de Android para instalarla.")
    }
  }

  fun registerChannels(engine: FlutterEngine) {
    // Eventos de archivos nuevos en las carpetas de WhatsApp
    // (FileObserver nativo; Dart escanea y decide).
    EventChannel(engine.dartExecutor.binaryMessenger, "mauriexplorer/whatsapp_events")
      .setStreamHandler(object : EventChannel.StreamHandler {
        override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
          WhatsAppWatcher.eventSink = events
        }
        override fun onCancel(arguments: Any?) {
          WhatsAppWatcher.eventSink = null
        }
      })
    // USB directa (v2.0.31): permiso, progreso y desconexión.
    EventChannel(engine.dartExecutor.binaryMessenger, "mauriexplorer/usb_direct")
      .setStreamHandler(object : EventChannel.StreamHandler {
        override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
          UsbDirect.eventSink = events
        }
        override fun onCancel(arguments: Any?) { UsbDirect.eventSink = null }
      })
    EventChannel(engine.dartExecutor.binaryMessenger, "mauriexplorer/volumes")
      .setStreamHandler(object : EventChannel.StreamHandler {
        override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
          volumeSink = events
          registerVolumeWatchers()
          pushVolumes()
        }
        override fun onCancel(arguments: Any?) { volumeSink = null }
      })
    MethodChannel(engine.dartExecutor.binaryMessenger, "mauriexplorer/native").setMethodCallHandler { call, result ->
      if (call.method.startsWith("usbDirect")) {
        @Suppress("UNCHECKED_CAST")
        UsbDirect.handle(call.method,
          call.arguments as? Map<String, Any?>, result)
        return@setMethodCallHandler
      }
      when (call.method) {
        "hasAllFiles" -> result.success(if (Build.VERSION.SDK_INT>=30) Environment.isExternalStorageManager() else true)
        "requestAllFiles" -> { if (Build.VERSION.SDK_INT>=30) {
            try { startActivityCompat(Intent(Settings.ACTION_MANAGE_APP_ALL_FILES_ACCESS_PERMISSION,
              Uri.parse("package:${appContext.packageName}"))) }
            catch(e: Exception) { startActivityCompat(Intent(Settings.ACTION_MANAGE_ALL_FILES_ACCESS_PERMISSION)) } }
          result.success(null) }
        "storageInfo" -> { // Espacio real del volumen vía StatFs (anillo % de la home)
          val path = call.argument<String>("path") ?: Environment.getExternalStorageDirectory().absolutePath
          try { val fs = StatFs(path)
            val total = fs.totalBytes; val available = fs.availableBytes
            result.success(mapOf("totalBytes" to total, "availableBytes" to available,
              "usedBytes" to (total - available), "path" to path))
          } catch(e: Exception) { result.success(mapOf("totalBytes" to 0L,
            "availableBytes" to 0L, "usedBytes" to 0L, "path" to path)) } }
        "volumes" -> {
          // Solo rutas montadas (interno + externas utilizables).
          result.success(storageVolumesInfo()
            .filter { isMountedState(it["state"] as String? ?: "") }
            .map { it["path"] as String }
            .filter { it.isNotEmpty() }) }
        "storageVolumes" -> result.success(storageSnapshotInfo())
        "requestVolumeAccess" -> {
          // Concesión SAF para un volumen extraíble sin acceso
          // directo (montado o detectado sin montar): selector del
          // sistema sobre ese volumen si se localiza por ruta o
          // uuid; si no, selector genérico para que Mauricio elija
          // la USB si Android la expone. Permiso persistente.
          val path = call.argument<String>("path") ?: ""
          var launched = false
          if (Build.VERSION.SDK_INT >= 29) {
            try {
              val sm = appContext.getSystemService(Context.STORAGE_SERVICE) as StorageManager
              val vol = sm.storageVolumes.firstOrNull { v ->
                val dirPath = volumeDir(v)?.absolutePath
                val uuid = volumeUuid(v)
                dirPath == path || (uuid != null && path == "/storage/$uuid") ||
                  (uuid != null && path == uuid)
              }
              if (vol != null && activity() != null) {
                activity()?.startActivityForResult(vol.createOpenDocumentTreeIntent(), 4814)
                launched = true
              }
            } catch (e: Exception) {}
          }
          if (!launched) {
            try {
              if (activity() != null) {
                activity()?.startActivityForResult(Intent(Intent.ACTION_OPEN_DOCUMENT_TREE), 4814)
                launched = true
              }
            } catch (e: Exception) {}
          }
          result.success(launched)
        }
        "installApk" -> result.success(installApk(call.argument<String>("path") ?: ""))
        "openInstallPermissionSettings" -> {
          // Ajustes de «instalar aplicaciones desconocidas» para
          // MauriExplorerAr; al volver, el visor se redibuja y
          // Mauricio pulsa Instalar otra vez (sin pantalla blanca).
          var launched = false
          if (Build.VERSION.SDK_INT >= 26) {
            try {
              startActivityCompat(Intent(
                Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                Uri.parse("package:${appContext.packageName}")))
              launched = true
            } catch (e: Exception) {}
          }
          if (!launched) {
            try {
              startActivityCompat(Intent(Settings.ACTION_SECURITY_SETTINGS))
              launched = true
            } catch (e: Exception) {}
          }
          result.success(launched)
        }
        "openUrl" -> {
          val url = call.argument<String>("url") ?: ""
          try {
            startActivityCompat(Intent(Intent.ACTION_VIEW, android.net.Uri.parse(url)).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
            result.success(true)
          } catch (e: Exception) { result.success(false) } }
        "openWith" -> { val f = File(call.argument<String>("path")!!)
          val uri = FileProvider.getUriForFile(appContext, "${appContext.packageName}.fileprovider", f)
          try { startActivityCompat(Intent(Intent.ACTION_VIEW).setDataAndType(uri, call.argument<String>("mime") ?: "*/*")
            .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_ACTIVITY_NEW_TASK))
            result.success(true) } catch(e: Exception) { result.success(false) } }
        "apkInfo" -> {
          // En segundo plano: leer un APK grande en el hilo de la
          // plataforma dejaba el visor esperando (y al repetir la
          // apertura parecía pantalla blanca). Si el APK no se
          // puede leer se devuelve ok=false con mensaje en
          // español; el visor enseña error con Reintentar/Volver
          // y mantiene Instalar/Guardar disponibles.
          val p = call.argument<String>("path") ?: ""
          Thread {
            val out: Map<String, Any?> = try {
              val info = appContext.packageManager.getPackageArchiveInfo(
                p, PackageManager.GET_PERMISSIONS)
              if (info == null) {
                mapOf("ok" to false,
                  "message" to "Android no pudo leer este APK. Puede estar dañado o incompleto; vuelve a descargarlo o cópialo de nuevo.",
                  "label" to File(p).name, "package" to "-",
                  "versionName" to "-", "versionCode" to "-",
                  "permissions" to emptyList<String>())
              } else {
                mapOf("ok" to true,
                  "label" to (info.applicationInfo
                    ?.loadLabel(appContext.packageManager)?.toString()
                    ?: File(p).name),
                  "package" to (info.packageName ?: "-"),
                  "versionName" to (info.versionName ?: "-"),
                  "versionCode" to info.longVersionCode.toString(),
                  "permissions" to (info.requestedPermissions?.toList()
                    ?: emptyList<String>()))
              }
            } catch (e: Exception) {
              mapOf("ok" to false,
                "message" to "No se pudo leer la información de este APK. Inténtalo de nuevo o guarda una copia y ábrelo desde Descargas.",
                "label" to File(p).name, "package" to "-",
                "versionName" to "-", "versionCode" to "-",
                "permissions" to emptyList<String>())
            }
            Handler(Looper.getMainLooper()).post { result.success(out) }
          }.start()
        }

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
            ContextCompat.checkSelfPermission(appContext, it) != PackageManager.PERMISSION_GRANTED }
          if (missing.isNotEmpty())
            activity()?.let { ActivityCompat.requestPermissions(it, missing.toTypedArray(), 4812) }
          result.success(missing.isEmpty())
        }
        // Segundo plano (v2.0.5): servicio en primer plano con
        // notificación persistente mientras un servidor está encendido.
        "startKeepAlive" -> {
          if (Build.VERSION.SDK_INT >= 33 &&
              ContextCompat.checkSelfPermission(appContext, Manifest.permission.POST_NOTIFICATIONS) !=
                PackageManager.PERMISSION_GRANTED) {
            activity()?.let { ActivityCompat.requestPermissions(it,
              arrayOf(Manifest.permission.POST_NOTIFICATIONS), 4813) }
          }
          result.success(KeepAliveService.start(appContext))
        }
        "stopKeepAlive" -> {
          KeepAliveService.stop(appContext)
          result.success(null)
        }
        // v2.0.24: MulticastLock para que Android no filtre el
        // broadcast de descubrimiento de la red local con la
        // pantalla apagada o la app en segundo plano.
        "acquireMulticastLock" -> {
          try {
            if (multicastLock == null) {
              val wm = appContext.getSystemService(Context.WIFI_SERVICE)
                as WifiManager
              multicastLock = wm.createMulticastLock("mauriexplorer-discovery")
                .apply { setReferenceCounted(false) }
            }
            if (multicastLock?.isHeld != true) multicastLock?.acquire()
            result.success(true)
          } catch (e: Exception) {
            result.success(false)
          }
        }
        "releaseMulticastLock" -> {
          try {
            if (multicastLock?.isHeld == true) multicastLock?.release()
          } catch (e: Exception) {}
          result.success(null)
        }
        "isIgnoringBatteryOptimizations" -> {
          val pm = appContext.getSystemService(Context.POWER_SERVICE) as PowerManager
          result.success(pm.isIgnoringBatteryOptimizations(appContext.packageName))
        }
        "requestIgnoreBatteryOptimizations" -> {
          val pm = appContext.getSystemService(Context.POWER_SERVICE) as PowerManager
          if (pm.isIgnoringBatteryOptimizations(appContext.packageName)) {
            result.success(true)
          } else {
            try {
              startActivityCompat(Intent(
                Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS,
                Uri.parse("package:${appContext.packageName}")))
            } catch (e: Exception) {
              try { startActivityCompat(Intent(
                Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS)) }
              catch (_: Exception) {}
            }
            result.success(false)
          }
        }
        // Miniaturas reales (v2.0.8): fotograma de vídeo, primera
        // página de PDF, miniatura incrustada de documentos Office,
        // carátula de audio e icono de APK. Caché JPEG en disco.
        "thumbnail" -> {
          val path = call.argument<String>("path") ?: ""
          Thread {
            val bytes = try { makeThumbnail(path) } catch (e: Exception) { null }
            Handler(Looper.getMainLooper()).post { result.success(bytes) }
          }.start()
        }
        // Duración de vídeo/audio en ms (v2.0.20: insignia de duración
        // en la galería del servidor explorable). -1 si no se conoce.
        "mediaDuration" -> {
          val path = call.argument<String>("path") ?: ""
          Thread {
            val ms = try { mediaDurationMs(path) } catch (e: Exception) { -1L }
            Handler(Looper.getMainLooper()).post { result.success(ms) }
          }.start()
        }
        // Archivos recibidos por SEND/SEND_MULTIPLE/VIEW: se copian a
        // Descargas/MauriExplorerAr/Recibidos y se devuelven rutas
        // reales. Antes se devolvían los content:// tal cual y la app
        // solo mostraba un contador: el archivo nunca llegaba.
        "sharedFiles" -> {
          Thread {
            val out = try { copySharedFiles() } catch (e: Exception) { emptyList() }
            Handler(Looper.getMainLooper()).post { result.success(out) }
          }.start()
        }
        // Apertura desde otra app (v2.0.28): petición VIEW/SEND
        // guardada por recordIncomingIntent; Dart la recoge una
        // sola vez por secuencia y abre el visor que corresponda.
        "takeIncomingOpen" -> {
          result.success(takeIncomingOpen())
        }
        // Servidor explorable persistente (v2.0.19): Dart empuja el
        // estado a la notificación y guarda el interruptor para que
        // el servicio y el receptor de arranque sepan si debe vivir.
        "updateServerNotification" -> {
          val title = call.argument<String>("title") ?: "Servidor explorable activo"
          val text = call.argument<String>("text") ?: ""
          KeepAliveService.updateNotification(appContext, title, text)
          result.success(null)
        }
        "setExploreSwitch" -> {
          val on = call.argument<Boolean>("on") ?: false
          KeepAliveService.setExploreSwitch(appContext, on)
          result.success(null)
        }
        "exploreSwitchOn" -> {
          result.success(KeepAliveService.exploreSwitchOn(appContext))
        }
        // Vigilancia de descargas de WhatsApp (v2.0.26): FileObserver
        // nativo sobre las carpetas de medios + notificaciones con
        // acciones. La lógica (vistos, reglas, historial) vive en Dart.
        "waStartWatch" -> {
          val dirs = call.argument<List<String>>("dirs") ?: emptyList()
          WhatsAppWatcher.startWatching(dirs)
          result.success(null)
        }
        "waStopWatch" -> {
          WhatsAppWatcher.stopWatching()
          WhatsAppWatcher.cancelPending(appContext)
          result.success(null)
        }
        "waNotifyPending" -> {
          val count = call.argument<Int>("count") ?: 0
          val name = call.argument<String>("name") ?: ""
          val paths = call.argument<List<String>>("paths") ?: emptyList()
          if (count > 0) WhatsAppWatcher.notifyPending(appContext, count, name, paths)
          else WhatsAppWatcher.cancelPending(appContext)
          result.success(null)
        }
        "waNotifySaved" -> {
          WhatsAppWatcher.notifySaved(appContext,
            call.argument<String>("text") ?: "")
          result.success(null)
        }
        "waSetSwitch" -> {
          WhatsAppWatcher.setSwitch(appContext,
            call.argument<Boolean>("on") ?: false)
          result.success(null)
        }
        "waSwitchOn" -> {
          result.success(WhatsAppWatcher.switchOn(appContext))
        }
        "waDismissed" -> {
          result.success(WhatsAppWatcher.takeDismissed(appContext))
        }
        // Petición de apertura guardada al tocar la notificación
        // de WhatsApp (v2.0.27): Dart la recoge una sola vez por
        // secuencia; null si no hay ninguna nueva.
        "waTakeOpenRequest" -> {
          result.success(takeWaOpenRequest())
        }
        else -> result.notImplemented()
      }
    }
  }


  var sharedCacheKey: String? = null
  var sharedCache: List<String> = emptyList()

  private fun copySharedFiles(): List<String> {
    val i = currentIntent ?: return emptyList()
    val uris = mutableListOf<Uri>()
    try {
      @Suppress("DEPRECATION")
      i.getParcelableExtra<Uri>(Intent.EXTRA_STREAM)?.let { uris.add(it) }
      @Suppress("DEPRECATION")
      i.getParcelableArrayListExtra<Uri>(Intent.EXTRA_STREAM)?.forEach { uris.add(it) }
    } catch (_: Exception) {}
    if (i.action == Intent.ACTION_VIEW) i.data?.let { uris.add(it) }
    if (uris.isEmpty()) return emptyList()
    val key = uris.joinToString("|") { it.toString() }
    if (key == sharedCacheKey) return sharedCache
    val dir = File(Environment.getExternalStorageDirectory(),
        "Download/MauriExplorerAr/Recibidos")
    dir.mkdirs()
    val out = mutableListOf<String>()
    for (uri in uris) {
      try {
        var name = "recibido"
        appContext.contentResolver.query(uri, null, null, null, null)?.use { c ->
          val idx = c.getColumnIndex(android.provider.OpenableColumns.DISPLAY_NAME)
          if (idx >= 0 && c.moveToFirst()) c.getString(idx)?.let { name = it }
        }
        if (name == "recibido") {
          uri.lastPathSegment?.substringAfterLast('/')?.let {
            if (it.isNotBlank()) name = it }
        }
        name = name.replace(Regex("[/\\\\]"), "_")
        var dest = File(dir, name)
        var n = 1
        while (dest.exists()) {
          val dot = name.lastIndexOf('.')
          dest = if (dot > 0) File(dir, "${name.substring(0, dot)} ($n)${name.substring(dot)}")
                 else File(dir, "$name ($n)")
          n++
        }
        appContext.contentResolver.openInputStream(uri)?.use { input ->
          dest.outputStream().use { output -> input.copyTo(output) }
        }
        if (dest.exists() && dest.length() >= 0) out.add(dest.absolutePath)
      } catch (_: Exception) {}
    }
    sharedCacheKey = key
    sharedCache = out
    return out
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
    appContext.contentResolver.query(uri, projection, selection, args, sort)?.use { c ->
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

  private fun thumbCacheFile(f: File): File {
    val dir = File(appContext.cacheDir, "thumbs").apply { mkdirs() }
    val key = f.absolutePath + "|" + f.lastModified() + "|" + f.length()
    val hash = MessageDigest.getInstance("MD5")
      .digest(key.toByteArray()).joinToString("") { "%02x".format(it) }
    return File(dir, "$hash.jpg")
  }

  private fun makeThumbnail(path: String): ByteArray? {
    val f = File(path)
    if (!f.isFile || f.length() == 0L) return null
    val cache = thumbCacheFile(f)
    if (cache.isFile && cache.length() > 0) return cache.readBytes()
    val ext = f.extension.lowercase()
    val bmp: Bitmap = when (ext) {
      // v2.0.20: imágenes también (la galería web del servidor las
      // pide reducidas; en la app se sigue usando Image.file).
      "jpg","jpeg","png","gif","webp","bmp","heic" -> imageThumb(f)
      "mp4","mkv","avi","mov","webm","3gp","ts","m4v" -> videoThumb(f)
      "pdf" -> pdfThumb(f)
      "docx","xlsx","pptx","odt","ods","odp","epub" -> zipThumb(f)
      "mp3","m4a","flac","ogg","opus","aac","wav" -> audioThumb(f)
      "apk" -> apkThumb(f)
      else -> null
    } ?: return null
    val scaled = scaleThumb(bmp, 240)
    val out = ByteArrayOutputStream()
    scaled.compress(Bitmap.CompressFormat.JPEG, 80, out)
    val bytes = out.toByteArray()
    try { cache.writeBytes(bytes) } catch (_: Exception) {}
    return bytes
  }

  private fun scaleThumb(b: Bitmap, max: Int): Bitmap {
    val w = b.width; val h = b.height
    if (w <= max && h <= max) return b
    val r = max.toFloat() / maxOf(w, h)
    return Bitmap.createScaledBitmap(b, (w * r).toInt().coerceAtLeast(1),
      (h * r).toInt().coerceAtLeast(1), true)
  }

  /// Imagen reducida a ~360 px respetando la orientación EXIF.
  private fun imageThumb(f: File): Bitmap? {
    return try {
      val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
      BitmapFactory.decodeFile(f.absolutePath, bounds)
      if (bounds.outWidth <= 0 || bounds.outHeight <= 0) return null
      var sample = 1
      while (bounds.outWidth / (sample * 2) >= 360 &&
          bounds.outHeight / (sample * 2) >= 360) sample *= 2
      val opts = BitmapFactory.Options().apply { inSampleSize = sample }
      var bmp = BitmapFactory.decodeFile(f.absolutePath, opts) ?: return null
      try {
        val exif = android.media.ExifInterface(f.absolutePath)
        val rot = when (exif.getAttributeInt(
            android.media.ExifInterface.TAG_ORIENTATION,
            android.media.ExifInterface.ORIENTATION_NORMAL)) {
          android.media.ExifInterface.ORIENTATION_ROTATE_90 -> 90f
          android.media.ExifInterface.ORIENTATION_ROTATE_180 -> 180f
          android.media.ExifInterface.ORIENTATION_ROTATE_270 -> 270f
          else -> 0f
        }
        if (rot != 0f) {
          val m = android.graphics.Matrix().apply { postRotate(rot) }
          bmp = Bitmap.createBitmap(bmp, 0, 0, bmp.width, bmp.height, m, true)
        }
      } catch (_: Exception) {}
      bmp
    } catch (_: Exception) { null }
  }

  private fun mediaDurationMs(path: String): Long {
    val r = MediaMetadataRetriever()
    return try {
      r.setDataSource(path)
      r.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)
        ?.toLongOrNull() ?: -1L
    } catch (_: Exception) { -1L } finally {
      try { r.release() } catch (_: Exception) {}
    }
  }

  private fun videoThumb(f: File): Bitmap? {
    if (Build.VERSION.SDK_INT >= 29) {
      try {
        return ThumbnailUtils.createVideoThumbnail(
          f, Size(240, 240), CancellationSignal())
      } catch (_: Exception) {}
    }
    val r = MediaMetadataRetriever()
    return try {
      r.setDataSource(f.absolutePath)
      r.getFrameAtTime(1_000_000, MediaMetadataRetriever.OPTION_CLOSEST_SYNC)
        ?: r.frameAtTime
    } catch (_: Exception) { null } finally { try { r.release() } catch (_: Exception) {} }
  }

  private fun pdfThumb(f: File): Bitmap? {
    var fd: ParcelFileDescriptor? = null
    var renderer: PdfRenderer? = null
    return try {
      fd = ParcelFileDescriptor.open(f, ParcelFileDescriptor.MODE_READ_ONLY)
      renderer = PdfRenderer(fd)
      if (renderer.pageCount == 0) return null
      val page = renderer.openPage(0)
      val w = 240
      val h = (240f * page.height / page.width.coerceAtLeast(1)).toInt()
        .coerceIn(1, 340)
      val bmp = Bitmap.createBitmap(w, h, Bitmap.Config.ARGB_8888)
      Canvas(bmp).drawColor(Color.WHITE)
      page.render(bmp, null, null, PdfRenderer.Page.RENDER_MODE_FOR_DISPLAY)
      page.close()
      bmp
    } catch (_: Exception) { null } finally {
      try { renderer?.close() } catch (_: Exception) {}
      try { fd?.close() } catch (_: Exception) {}
    }
  }

  private fun zipThumb(f: File): Bitmap? {
    return try {
      ZipFile(f).use { zip ->
        val names = listOf("docProps/thumbnail.jpeg", "docProps/thumbnail.jpg",
          "Thumbnails/thumbnail.png", "Thumbnails/thumbnail.jpeg",
          "META-INF/thumbnail.png")
        for (n in names) {
          val e = zip.getEntry(n) ?: continue
          if (e.size > 4_000_000) continue
          val bytes = zip.getInputStream(e).readBytes()
          BitmapFactory.decodeByteArray(bytes, 0, bytes.size)?.let { return it }
        }
        // EPUB: portada declarada en el OPF (aproximación: primera
        // imagen con "cover" en el nombre).
        val entries = zip.entries()
        while (entries.hasMoreElements()) {
          val e = entries.nextElement()
          val n = e.name.lowercase()
          if (n.contains("cover") && (n.endsWith(".jpg") || n.endsWith(".jpeg") || n.endsWith(".png"))
              && e.size in 1..4_000_000) {
            val bytes = zip.getInputStream(e).readBytes()
            BitmapFactory.decodeByteArray(bytes, 0, bytes.size)?.let { return it }
          }
        }
        null
      }
    } catch (_: Exception) { null }
  }

  private fun audioThumb(f: File): Bitmap? {
    val r = MediaMetadataRetriever()
    return try {
      r.setDataSource(f.absolutePath)
      val art = r.embeddedPicture ?: return null
      BitmapFactory.decodeByteArray(art, 0, art.size)
    } catch (_: Exception) { null } finally { try { r.release() } catch (_: Exception) {} }
  }

  private fun apkThumb(f: File): Bitmap? {
    return try {
      val info = appContext.packageManager.getPackageArchiveInfo(f.absolutePath, 0)
        ?: return null
      info.applicationInfo?.sourceDir = f.absolutePath
      info.applicationInfo?.publicSourceDir = f.absolutePath
      val d = info.applicationInfo?.loadIcon(appContext.packageManager) ?: return null
      val bmp = Bitmap.createBitmap(192, 192, Bitmap.Config.ARGB_8888)
      val canvas = Canvas(bmp)
      d.setBounds(0, 0, 192, 192)
      d.draw(canvas)
      bmp
    } catch (_: Exception) { null }
  }

}
