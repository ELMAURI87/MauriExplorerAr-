package com.mauridev.mauriexplorer

import android.app.Application
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.FlutterEngineCache
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugins.GeneratedPluginRegistrant

/// Aplicación con motor Flutter en caché (v2.0.19).
///
/// El servidor explorable vive en Dart (LocalNode). Con el motor
/// creado por la actividad, deslizar la app fuera de recientes
/// destruía actividad y motor: el servidor moría aunque el servicio
/// en primer plano siguiera vivo. Ahora el motor se crea aquí, se
/// guarda en FlutterEngineCache y la actividad lo reutiliza sin
/// destruirlo al cerrarse (shouldDestroyEngineWithHost = false), así
/// el servidor sigue respondiendo con la app cerrada mientras el
/// servicio en primer plano mantenga el proceso. Si el sistema mata
/// el proceso, el servicio pegajoso lo resucita, la Application crea
/// un motor nuevo y Dart rearranca el servidor si el interruptor
/// quedó encendido.
/// Creado por Mauricio Flores.
class MauriApplication : Application() {
  override fun onCreate() {
    super.onCreate()
    val engine = FlutterEngine(this)
    FlutterEngineCache.getInstance().put(ENGINE_ID, engine)
    GeneratedPluginRegistrant.registerWith(engine)
    NativeBridge.register(this, engine)
    engine.dartExecutor.executeDartEntrypoint(
      DartExecutor.DartEntrypoint.createDefault())
  }

  companion object {
    const val ENGINE_ID = "mauri_engine"
  }
}
