package com.mauridev.mauriexplorer

import android.app.AlarmManager
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.PowerManager
import androidx.core.content.ContextCompat
import io.flutter.plugin.common.MethodChannel

/// Servicio en primer plano del servidor explorable (v2.0.19).
///
/// Petición de Mauricio: con el interruptor del servidor encendido,
/// el servidor se mantiene activo siempre, aunque cierre la app, y
/// se ve un icono de actividad en segundo plano. Solo se detiene al
/// apagar el interruptor en la app o con «Detener» en la
/// notificación.
///
/// Cómo se consigue:
/// - El motor Flutter vive en caché (MauriApplication) y sobrevive a
///   la actividad; este servicio mantiene el proceso en primer
///   plano para que Android no lo mate.
/// - onTaskRemoved NO detiene nada: deslizar fuera de recientes
///   cierra la ventana, no el servidor.
/// - START_STICKY: si el sistema mata el proceso, el servicio
///   resucita y Dart rearranca el servidor (interruptor guardado).
/// - Android 15 limita los servicios dataSync a unas 6 h al día:
///   onTimeout detiene el servicio como exige el sistema, programa
///   un rearranque con alarma y deja una notificación para
///   reactivarlo con un toque; al abrir la app también se reactiva.
/// Creado por Mauricio Flores.
class KeepAliveService : Service() {
  private var wakeLock: PowerManager.WakeLock? = null
  private var stopFallback: Runnable? = null

  override fun onBind(intent: Intent?): IBinder? = null

  override fun onCreate() {
    super.onCreate()
    running = true
    ensureChannel(this)
  }

  override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
    when (intent?.action) {
      ACTION_STOP -> {
        stopExplore()
        return START_NOT_STICKY
      }
      else -> {
        startForegroundWithSavedState()
        acquireWakeLock()
        // Si el proceso resucitó sin Dart listo aún, Dart rearranca
        // el servidor al leer el interruptor guardado (restoreExplore).
        return START_STICKY
      }
    }
  }

  /// Deslizar la app fuera de recientes NO detiene el servidor:
  /// solo se detiene con el interruptor o con «Detener».
  override fun onTaskRemoved(rootIntent: Intent?) {
    // Nada: el servicio y el motor en caché siguen vivos.
  }

  /// Android 15 (API 35): límite diario de dataSync alcanzado.
  /// Hay que salir de primer plano; se programa el rearranque y se
  /// avisa con una notificación que permite reactivar con un toque.
  override fun onTimeout(startId: Int) {
    try {
      if (Build.VERSION.SDK_INT >= 24) stopForeground(STOP_FOREGROUND_REMOVE)
      else @Suppress("DEPRECATION") stopForeground(true)
    } catch (_: Exception) {}
    releaseWakeLock()
    scheduleRestart(this)
    postPausedNotification(this)
    stopSelf()
  }

  override fun onDestroy() {
    running = false
    stopFallback?.let { Handler(Looper.getMainLooper()).removeCallbacks(it) }
    releaseWakeLock()
    try {
      if (Build.VERSION.SDK_INT >= 24) stopForeground(STOP_FOREGROUND_REMOVE)
      else @Suppress("DEPRECATION") stopForeground(true)
    } catch (_: Exception) {}
    super.onDestroy()
  }

  private fun stopExplore() {
    setExploreSwitch(this, false)
    // v2.0.26: si la vigilancia de WhatsApp sigue encendida, el
    // servicio NO se detiene: solo se apaga el servidor (Dart
    // conserva el motivo «whatsapp» y el servicio sigue vivo).
    val keepForWhatsApp = WhatsAppWatcher.switchOn(this)
    fun maybeStop() {
      if (!keepForWhatsApp) stopSelf()
    }
    val channel = NativeBridge.serverControl
    if (channel == null) {
      maybeStop()
      return
    }
    // Dart detiene el servidor y, al no quedar motivos, llama a
    // stopKeepAlive. Si no responde en 4 s, se para igualmente.
    val fallback = Runnable { maybeStop() }
    stopFallback = fallback
    Handler(Looper.getMainLooper()).postDelayed(fallback, 4000)
    try {
      channel.invokeMethod("stopExplore", null, object : MethodChannel.Result {
        override fun success(result: Any?) {
          Handler(Looper.getMainLooper()).removeCallbacks(fallback)
          maybeStop()
        }
        override fun error(code: String, message: String?, details: Any?) {
          Handler(Looper.getMainLooper()).removeCallbacks(fallback)
          maybeStop()
        }
        override fun notImplemented() {
          Handler(Looper.getMainLooper()).removeCallbacks(fallback)
          maybeStop()
        }
      })
    } catch (_: Exception) {
      maybeStop()
    }
  }

  private fun startForegroundWithSavedState() {
    val prefs = prefs(this)
    val title = prefs.getString(KEY_TITLE, DEFAULT_TITLE) ?: DEFAULT_TITLE
    val text = prefs.getString(KEY_TEXT, DEFAULT_TEXT) ?: DEFAULT_TEXT
    val notif = buildNotification(this, title, text)
    try {
      if (Build.VERSION.SDK_INT >= 29) {
        startForeground(NOTIF_ID, notif,
          ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC)
      } else {
        startForeground(NOTIF_ID, notif)
      }
    } catch (e: Exception) {
      try { startForeground(NOTIF_ID, notif) } catch (_: Exception) {}
    }
  }

  private fun acquireWakeLock() {
    try {
      if (wakeLock?.isHeld == true) return
      val pm = getSystemService(POWER_SERVICE) as PowerManager
      wakeLock = pm.newWakeLock(
        PowerManager.PARTIAL_WAKE_LOCK, "MauriExplorerAr:servidor").apply {
        setReferenceCounted(false)
        acquire()
      }
    } catch (_: Exception) {}
  }

  private fun releaseWakeLock() {
    try { if (wakeLock?.isHeld == true) wakeLock?.release() } catch (_: Exception) {}
    wakeLock = null
  }

  companion object {
    const val CHANNEL_ID = "mauriexplorer_servidor"
    const val NOTIF_ID = 48126
    const val PAUSED_NOTIF_ID = 48127
    const val ACTION_START = "com.mauridev.mauriexplorer.SERVER_START"
    const val ACTION_STOP = "com.mauridev.mauriexplorer.SERVER_STOP"
    const val ACTION_RESTART = "com.mauridev.mauriexplorer.SERVER_RESTART"
    private const val PREFS = "server_state"
    private const val KEY_ON = "explore_on"
    private const val KEY_TITLE = "notif_title"
    private const val KEY_TEXT = "notif_text"
    private const val DEFAULT_TITLE = "Servidor explorable activo"
    private const val DEFAULT_TEXT =
      "Activo en segundo plano: seguirá funcionando aunque cierres la app."

    @Volatile var running: Boolean = false

    fun prefs(context: Context) =
      context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)

    fun exploreSwitchOn(context: Context): Boolean =
      prefs(context).getBoolean(KEY_ON, false)

    fun setExploreSwitch(context: Context, on: Boolean) {
      prefs(context).edit().putBoolean(KEY_ON, on).apply()
    }

    fun start(context: Context): Boolean {
      return try {
        ContextCompat.startForegroundService(
          context,
          Intent(context, KeepAliveService::class.java).setAction(ACTION_START))
        true
      } catch (e: Exception) {
        false
      }
    }

    fun stop(context: Context) {
      try {
        context.stopService(Intent(context, KeepAliveService::class.java))
      } catch (_: Exception) {}
    }

    /// Dart empuja el estado (dirección, carpetas, conexiones): se
    /// guarda para rearranques y se refresca la notificación viva.
    fun updateNotification(context: Context, title: String, text: String) {
      prefs(context).edit()
        .putString(KEY_TITLE, title)
        .putString(KEY_TEXT, text)
        .apply()
      if (!running) return
      try {
        val nm = context.getSystemService(NotificationManager::class.java)
        nm.notify(NOTIF_ID, buildNotification(context, title, text))
      } catch (_: Exception) {}
    }

    fun ensureChannel(context: Context) {
      if (Build.VERSION.SDK_INT >= 26) {
        val nm = context.getSystemService(NotificationManager::class.java)
        if (nm.getNotificationChannel(CHANNEL_ID) == null) {
          nm.createNotificationChannel(NotificationChannel(
            CHANNEL_ID, "Servidor en segundo plano",
            NotificationManager.IMPORTANCE_LOW).apply {
            description =
              "Icono de actividad mientras el servidor explorable está encendido"
            setShowBadge(false)
          })
        }
      }
    }

    fun buildNotification(context: Context, title: String, text: String): Notification {
      ensureChannel(context)
      val open = PendingIntent.getActivity(
        context, 0,
        Intent(context, MainActivity::class.java)
          .addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP),
        PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)
      val stop = PendingIntent.getService(
        context, 1,
        Intent(context, KeepAliveService::class.java).setAction(ACTION_STOP),
        PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)
      val builder = if (Build.VERSION.SDK_INT >= 26)
          Notification.Builder(context, CHANNEL_ID)
        else @Suppress("DEPRECATION") Notification.Builder(context)
      return builder
        .setSmallIcon(R.mipmap.ic_launcher)
        .setContentTitle(title)
        .setContentText(text)
        .setStyle(Notification.BigTextStyle().bigText(text))
        .setSubText("Creado por Mauricio Flores")
        .setContentIntent(open)
        .addAction(Notification.Action.Builder(
          null, "Detener", stop).build())
        .addAction(Notification.Action.Builder(
          null, "Abrir la app", open).build())
        .setOngoing(true)
        .setOnlyAlertOnce(true)
        .setShowWhen(false)
        .setCategory(Notification.CATEGORY_SERVICE)
        .setPriority(Notification.PRIORITY_LOW)
        .build()
    }

    /// Aviso cuando el sistema impide arrancar o pausa el servicio
    /// (arranque del teléfono o límite de Android 15): un toque lo
    /// reactiva, porque el toque del usuario sí permite arrancar.
    fun postPausedNotification(context: Context) {
      ensureChannel(context)
      val start = PendingIntent.getService(
        context, 2,
        Intent(context, KeepAliveService::class.java).setAction(ACTION_START),
        PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)
      val builder = if (Build.VERSION.SDK_INT >= 26)
          Notification.Builder(context, CHANNEL_ID)
        else @Suppress("DEPRECATION") Notification.Builder(context)
      val notif = builder
        .setSmallIcon(R.mipmap.ic_launcher)
        .setContentTitle("Servidor explorable en pausa")
        .setContentText(
          "Android lo detuvo (límite del sistema). Toca para reactivarlo.")
        .setContentIntent(start)
        .addAction(Notification.Action.Builder(
          null, "Reactivar", start).build())
        .setAutoCancel(true)
        .setCategory(Notification.CATEGORY_SERVICE)
        .setPriority(Notification.PRIORITY_LOW)
        .build()
      try {
        context.getSystemService(NotificationManager::class.java)
          .notify(PAUSED_NOTIF_ID, notif)
      } catch (_: Exception) {}
    }

    /// Rearranque tras el límite dataSync de Android 15: alarma
    /// reloj (su entrega permite arrancar el servicio) a los 2 min.
    fun scheduleRestart(context: Context) {
      try {
        val am = context.getSystemService(Context.ALARM_SERVICE) as AlarmManager
        val pi = PendingIntent.getBroadcast(
          context, 3,
          Intent(context, ServerRestartReceiver::class.java)
            .setAction(ACTION_RESTART),
          PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)
        val at = System.currentTimeMillis() + 2 * 60 * 1000L
        val show = PendingIntent.getActivity(
          context, 4,
          Intent(context, MainActivity::class.java),
          PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)
        am.setAlarmClock(AlarmManager.AlarmClockInfo(at, show), pi)
      } catch (_: Exception) {}
    }
  }
}
