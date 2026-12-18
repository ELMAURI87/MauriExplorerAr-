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
    // v2.0.26: toque en la notificación de WhatsApp con la app ya
    // abierta: Dart abre la sección y el diálogo de guardar.
    if (intent.getBooleanExtra(WhatsAppWatcher.EXTRA_WA_OPEN, false)) {
      intent.removeExtra(WhatsAppWatcher.EXTRA_WA_OPEN)
      NativeBridge.waControl?.invokeMethod("waOpen", null)
    }
  }

  override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
    super.onActivityResult(requestCode, resultCode, data)
    NativeBridge.onActivityResult(requestCode, resultCode, data)
  }
}
