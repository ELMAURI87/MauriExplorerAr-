package com.mauridev.mauriexplorer

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import android.os.PowerManager

/// Servicio en primer plano (v2.0.5): mantiene vivo el proceso mientras
/// hay un servidor encendido (explorable, HTTP/FTP locales, PasaArchivos),
/// que viven en Dart. Sin esto Android podía matar la app en segundo plano
/// y los servidores dejaban de responder. Notificación persistente visible
/// + wake lock parcial solo mientras el servicio está activo.
/// Creado por Mauricio Flores.
class KeepAliveService : Service() {
  private var wakeLock: PowerManager.WakeLock? = null

  override fun onBind(intent: Intent?): IBinder? = null

  override fun onCreate() {
    super.onCreate()
    if (Build.VERSION.SDK_INT >= 26) {
      val nm = getSystemService(NotificationManager::class.java)
      if (nm.getNotificationChannel(CHANNEL_ID) == null) {
        nm.createNotificationChannel(NotificationChannel(
          CHANNEL_ID, "Servidor en segundo plano",
          NotificationManager.IMPORTANCE_LOW).apply {
          description = "Aviso visible mientras un servidor de MauriExplorerAr está encendido"
          setShowBadge(false)
        })
      }
    }
  }

  override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
    val notif = buildNotification()
    try {
      if (Build.VERSION.SDK_INT >= 29) {
        startForeground(NOTIF_ID, notif,
          ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC)
      } else {
        startForeground(NOTIF_ID, notif)
      }
    } catch (e: Exception) {
      // Si el tipo no se acepta en este Android, al menos en primer plano.
      try { startForeground(NOTIF_ID, notif) } catch (_: Exception) {}
    }
    acquireWakeLock()
    // Si Android lo mata, no resucitar solo: los servidores Dart ya no
    // estarían; la notificación mentiría. Se rearranca al encender un servidor.
    return START_NOT_STICKY
  }

  override fun onDestroy() {
    releaseWakeLock()
    try {
      if (Build.VERSION.SDK_INT >= 24) stopForeground(STOP_FOREGROUND_REMOVE)
      else @Suppress("DEPRECATION") stopForeground(true)
    } catch (_: Exception) {}
    super.onDestroy()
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

  private fun buildNotification(): Notification {
    val open = PendingIntent.getActivity(
      this, 0,
      Intent(this, MainActivity::class.java)
        .addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP),
      PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)
    val builder = if (Build.VERSION.SDK_INT >= 26)
        Notification.Builder(this, CHANNEL_ID)
      else @Suppress("DEPRECATION") Notification.Builder(this)
    return builder
      .setSmallIcon(R.mipmap.ic_launcher)
      .setContentTitle("MauriExplorerAr activo en segundo plano")
      .setContentText("Servidor encendido: puedes salir de la app y seguirá respondiendo.")
      .setSubText("Creado por Mauricio Flores")
      .setContentIntent(open)
      .setOngoing(true)
      .setOnlyAlertOnce(true)
      .setShowWhen(false)
      .setCategory(Notification.CATEGORY_SERVICE)
      .setPriority(Notification.PRIORITY_LOW)
      .build()
  }

  companion object {
    const val CHANNEL_ID = "mauriexplorer_servidor"
    const val NOTIF_ID = 48126
  }
}
