package com.mauridev.mauriexplorer

import android.content.Context
import android.content.Intent
import android.os.Bundle
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.FlutterEngineCache

/// Actividad fina (v2.0.19): usa el motor en caché de
/// MauriApplication y NO lo destruye al cerrarse, para que el
/// servidor explorable siga vivo con la app cerrada. Los canales
/// nativos viven en NativeBridge, registrados desde la Application.
/// Creado por Mauricio Flores.
class MainActivity : FlutterActivity() {

  override fun provideFlutterEngine(context: Context): FlutterEngine? =
    FlutterEngineCache.getInstance().get(MauriApplication.ENGINE_ID)

  override fun shouldDestroyEngineWithHost(): Boolean = false

  override fun configureFlutterEngine(engine: FlutterEngine) {
    // Sin registro aquí: plugins y canales ya están registrados
    // sobre el motor en caché desde MauriApplication.
  }

  override fun onCreate(savedInstanceState: Bundle?) {
    super.onCreate(savedInstanceState)
    NativeBridge.attachActivity(this)
    NativeBridge.currentIntent = intent
    // v2.0.27: la actividad también nace tocando la notificación
    // de WhatsApp (app cerrada de recientes con el proceso vivo):
    // el extra se consume aquí igual que en onNewIntent. Antes
    // onCreate no lo miraba y la app se abría sin diálogo.
    handleWaOpenIntent(intent)
    // v2.0.28: abrir un archivo desde otra app (VIEW/SEND, p. ej.
    // un PDF de WhatsApp elegido en «Abrir con»): se registra la
    // petición en onCreate igual que en onNewIntent.
    NativeBridge.recordIncomingIntent(intent)
  }

  private fun handleWaOpenIntent(intent: Intent) {
    if (intent.getBooleanExtra(WhatsAppWatcher.EXTRA_WA_OPEN, false)) {
      val path = intent.getStringExtra(WhatsAppWatcher.EXTRA_WA_PATH)
      intent.removeExtra(WhatsAppWatcher.EXTRA_WA_OPEN)
      intent.removeExtra(WhatsAppWatcher.EXTRA_WA_PATH)
      NativeBridge.recordWaOpen(path)
    }
  }

  override fun onDestroy() {
    NativeBridge.detachActivity(this)
    super.onDestroy()
  }

  override fun onNewIntent(intent: Intent) {
    super.onNewIntent(intent)
    setIntent(intent)
    NativeBridge.currentIntent = intent
    NativeBridge.sharedCacheKey = null
    // Toque en la notificación de WhatsApp con la app ya abierta:
    // se guarda la petición (con el archivo señalado) y Dart la
    // recoge para abrir el diálogo de guardar (v2.0.27).
    handleWaOpenIntent(intent)
    // Apertura desde otra app con la app ya abierta (v2.0.28).
    NativeBridge.recordIncomingIntent(intent)
  }

  override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
    super.onActivityResult(requestCode, resultCode, data)
    NativeBridge.onActivityResult(requestCode, resultCode, data)
  }
}
