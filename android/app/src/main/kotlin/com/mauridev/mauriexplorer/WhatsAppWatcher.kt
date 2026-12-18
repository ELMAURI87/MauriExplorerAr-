package com.mauridev.mauriexplorer

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.os.Build
import android.os.FileObserver
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.EventChannel
import java.io.File

/// Vigilancia de descargas de WhatsApp (v2.0.26).
///
/// Petición de Mauricio: al descargar un archivo o documento de un
/// chat de WhatsApp, MauriExplorerAr debe preguntarle dónde
/// guardarlo. WhatsApp guarda en su carpeta sin preguntar, así que
/// se vigilan sus carpetas de medios con FileObserver: cada archivo
/// nuevo avisa a Dart (que decide con sus reglas y su registro de
/// vistos) y, si hay que preguntar, se publica una notificación con
/// «Guardar en…» y «Dejar donde está».
///
/// El interruptor se guarda en preferencias (wa_state) para que el
/// servicio y el arranque del teléfono sepan si la vigilancia debe
/// seguir viva, igual que el servidor explorable.
/// Creado por Mauricio Flores.
object WhatsAppWatcher {
  const val CHANNEL_ID = "mauriexplorer_whatsapp"
  const val PENDING_NOTIF_ID = 48130
  const val SAVED_NOTIF_ID = 48131
  const val ACTION_DISMISS = "com.mauridev.mauriexplorer.WA_DISMISS"
  const val EXTRA_WA_OPEN = "wa_open"
  /// Archivo pendiente que señala la notificación (v2.0.27): el
  /// diálogo de guardar se abre para ese archivo, no «a ciegas».
  const val EXTRA_WA_PATH = "wa_path"
  private const val PREFS = "wa_state"
  private const val KEY_ON = "wa_on"
  private const val KEY_DISMISSED = "wa_dismissed"

  private val observers = mutableListOf<FileObserver>()
  private var observedDirs = setOf<String>()
  var eventSink: EventChannel.EventSink? = null

  fun prefs(context: Context) =
    context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)

  fun switchOn(context: Context): Boolean =
    prefs(context).getBoolean(KEY_ON, false)

  fun setSwitch(context: Context, on: Boolean) {
    prefs(context).edit().putBoolean(KEY_ON, on).apply()
  }

  /// Arranca (o rearma) los FileObserver sobre las carpetas que
  /// existan. Dart lo llama al activar y en cada escaneo, porque
  /// WhatsApp puede crear carpetas nuevas (notas de voz por fecha).
  fun startWatching(dirs: List<String>) {
    val existing = dirs.filter { File(it).isDirectory }.toSet()
    if (existing == observedDirs && observers.isNotEmpty()) return
    stopWatching()
    observedDirs = existing
    val mask = FileObserver.CLOSE_WRITE or FileObserver.MOVED_TO or
      FileObserver.CREATE
    for (dir in existing) {
      try {
        val obs = if (Build.VERSION.SDK_INT >= 29) {
          object : FileObserver(File(dir), mask) {
            override fun onEvent(event: Int, path: String?) {
              if (path != null) pushEvent("$dir/$path")
            }
          }
        } else {
          @Suppress("DEPRECATION")
          object : FileObserver(dir, mask) {
            override fun onEvent(event: Int, path: String?) {
              if (path != null) pushEvent("$dir/$path")
            }
          }
        }
        obs.startWatching()
        observers.add(obs)
      } catch (_: Exception) {}
    }
  }

  fun stopWatching() {
    for (o in observers) {
      try { o.stopWatching() } catch (_: Exception) {}
    }
    observers.clear()
    observedDirs = emptySet()
  }

  private fun pushEvent(path: String) {
    val sink = eventSink ?: return
    Handler(Looper.getMainLooper()).post {
      try { sink.success(mapOf("path" to path)) } catch (_: Exception) {}
    }
  }

  // ── Notificaciones ──────────────────────────────────────────────

  fun ensureChannel(context: Context) {
    if (Build.VERSION.SDK_INT >= 26) {
      val nm = context.getSystemService(NotificationManager::class.java)
      if (nm.getNotificationChannel(CHANNEL_ID) == null) {
        nm.createNotificationChannel(NotificationChannel(
          CHANNEL_ID, "Descargas de WhatsApp",
          NotificationManager.IMPORTANCE_DEFAULT).apply {
          description =
            "Aviso al descargar un archivo de WhatsApp para elegir dónde guardarlo"
        })
      }
    }
  }

  private fun openIntent(context: Context, path: String? = null): PendingIntent {
    val intent = Intent(context, MainActivity::class.java)
      .addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP)
      .putExtra(EXTRA_WA_OPEN, true)
    if (path != null) intent.putExtra(EXTRA_WA_PATH, path)
    return PendingIntent.getActivity(
      context, 10, intent,
      PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)
  }

  /// «Archivo nuevo de WhatsApp»: tocar abre la app en el diálogo de
  /// guardar; «Dejar donde está» marca los archivos como tratados
  /// sin abrir nada.
  fun notifyPending(context: Context, count: Int, firstName: String,
      paths: List<String>) {
    ensureChannel(context)
    val open = openIntent(context, paths.firstOrNull())
    val dismiss = PendingIntent.getBroadcast(
      context, 11,
      Intent(context, WaDismissReceiver::class.java)
        .setAction(ACTION_DISMISS)
        .putStringArrayListExtra("paths", ArrayList(paths)),
      PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)
    val title = if (count == 1) "Archivo nuevo de WhatsApp"
      else "$count archivos nuevos de WhatsApp"
    val text = if (count == 1) "«$firstName». Toca para elegir dónde guardarlo."
      else "«$firstName» y ${count - 1} más. Toca para elegir dónde guardarlos."
    val builder = if (Build.VERSION.SDK_INT >= 26)
        Notification.Builder(context, CHANNEL_ID)
      else @Suppress("DEPRECATION") Notification.Builder(context)
    val notif = builder
      .setSmallIcon(R.mipmap.ic_launcher)
      .setContentTitle(title)
      .setContentText(text)
      .setStyle(Notification.BigTextStyle().bigText(text))
      .setSubText("MauriExplorerAr · Creado por Mauricio Flores")
      .setContentIntent(open)
      .addAction(Notification.Action.Builder(null, "Guardar en…", open).build())
      .addAction(Notification.Action.Builder(
        null, "Dejar donde está", dismiss).build())
      .setAutoCancel(true)
      .setCategory(Notification.CATEGORY_MESSAGE)
      .build()
    try {
      context.getSystemService(NotificationManager::class.java)
        .notify(PENDING_NOTIF_ID, notif)
    } catch (_: Exception) {}
  }

  /// Aviso discreto cuando una regla guardó el archivo sola.
  fun notifySaved(context: Context, text: String) {
    ensureChannel(context)
    val builder = if (Build.VERSION.SDK_INT >= 26)
        Notification.Builder(context, CHANNEL_ID)
      else @Suppress("DEPRECATION") Notification.Builder(context)
    val notif = builder
      .setSmallIcon(R.mipmap.ic_launcher)
      .setContentTitle("Descarga de WhatsApp guardada")
      .setContentText(text)
      .setStyle(Notification.BigTextStyle().bigText(text))
      .setContentIntent(openIntent(context))
      .setAutoCancel(true)
      .setCategory(Notification.CATEGORY_STATUS)
      .setPriority(Notification.PRIORITY_LOW)
      .build()
    try {
      context.getSystemService(NotificationManager::class.java)
        .notify(SAVED_NOTIF_ID, notif)
    } catch (_: Exception) {}
  }

  fun cancelPending(context: Context) {
    try {
      context.getSystemService(NotificationManager::class.java)
        .cancel(PENDING_NOTIF_ID)
    } catch (_: Exception) {}
  }

  // ── «Dejar donde está» desde la notificación ────────────────────

  fun recordDismissed(context: Context, paths: List<String>) {
    val set = prefs(context).getStringSet(KEY_DISMISSED, emptySet())
      ?.toMutableSet() ?: mutableSetOf()
    set.addAll(paths)
    prefs(context).edit().putStringSet(KEY_DISMISSED, set).apply()
    cancelPending(context)
    // Si Dart está vivo, que lo aplique ya; si no, lo recogerá en
    // su próximo escaneo con takeDismissed().
    NativeBridge.waControl?.invokeMethod("waDismissed", null)
  }

  fun takeDismissed(context: Context): List<String> {
    val set = prefs(context).getStringSet(KEY_DISMISSED, emptySet())
      ?: emptySet()
    if (set.isNotEmpty()) {
      prefs(context).edit().remove(KEY_DISMISSED).apply()
    }
    return set.toList()
  }
}

/// Botón «Dejar donde está» de la notificación de WhatsApp.
class WaDismissReceiver : BroadcastReceiver() {
  override fun onReceive(context: Context, intent: Intent?) {
    val paths = intent?.getStringArrayListExtra("paths") ?: arrayListOf()
    WhatsAppWatcher.recordDismissed(context, paths)
  }
}
