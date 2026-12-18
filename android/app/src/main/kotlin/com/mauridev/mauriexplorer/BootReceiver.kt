package com.mauridev.mauriexplorer

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent

/// Rearranque del servidor explorable (v2.0.19).
///
/// Si el interruptor quedó encendido, tras reiniciar el teléfono (o
/// actualizar la app) el servicio vuelve a arrancar solo con su
/// notificación. Si Android impide arrancar el servicio en primer
/// plano desde el arranque, queda una notificación para reactivarlo
/// con un toque, y al abrir la app Dart también lo reactiva.
/// Creado por Mauricio Flores.
class BootReceiver : BroadcastReceiver() {
  override fun onReceive(context: Context, intent: Intent?) {
    // v2.0.26: también vuelve la vigilancia de WhatsApp si quedó
    // encendida (Dart la rearma al arrancar el motor).
    if (!KeepAliveService.exploreSwitchOn(context) &&
        !WhatsAppWatcher.switchOn(context)) return
    if (!KeepAliveService.start(context)) {
      KeepAliveService.postPausedNotification(context)
    }
  }
}

/// Rearranque programado tras el límite dataSync de Android 15.
class ServerRestartReceiver : BroadcastReceiver() {
  override fun onReceive(context: Context, intent: Intent?) {
    if (!KeepAliveService.exploreSwitchOn(context) &&
        !WhatsAppWatcher.switchOn(context)) return
    if (!KeepAliveService.start(context)) {
      KeepAliveService.postPausedNotification(context)
    }
  }
}
