// MauriExplorerAr v2.0.5 — mantenerse activa en segundo plano.
// Los servidores (explorable, HTTP/FTP locales, PasaArchivos) viven en
// Dart; sin servicio en primer plano Android podía matar el proceso al
// salir de la app. KeepAlive cuenta qué servidores están encendidos y
// arranca/para el servicio nativo (notificación persistente + wake lock)
// solo mientras haya al menos uno encendido.
// Creado por Mauricio Flores.
import 'package:flutter/services.dart';

class KeepAlive {
  static const _ch = MethodChannel('mauriexplorer/native');
  static final Set<String> _reasons = {};

  /// Servidores que ahora mismo mantienen la app en primer plano.
  static bool get active => _reasons.isNotEmpty;

  /// Último fallo al arrancar el servicio en primer plano (visible en
  /// las pantallas de servidor: sin él Android puede matar el servidor
  /// en segundo plano sin aviso).
  static String? lastError;

  /// Llamar al encender un servidor (motivo único por servidor).
  static Future<void> acquire(String reason) async {
    final wasEmpty = _reasons.isEmpty;
    _reasons.add(reason);
    if (!wasEmpty) return;
    try {
      final ok = await _ch.invokeMethod<bool>('startKeepAlive') ?? false;
      lastError = ok
          ? null
          : 'No se pudo activar el servicio en segundo plano: el '
              'servidor funcionará con la app abierta, pero Android '
              'podría detenerlo al salir.';
    } catch (e) {
      lastError = 'No se pudo activar el servicio en segundo plano: $e';
    }
  }

  /// Llamar al apagar un servidor; al apagarse el último, para el servicio.
  static Future<void> release(String reason) async {
    _reasons.remove(reason);
    if (_reasons.isNotEmpty) return;
    try {
      await _ch.invokeMethod('stopKeepAlive');
    } catch (_) {}
  }

  /// ¿Android deja a la app sin optimización de batería?
  static Future<bool> batteryExempt() async {
    try {
      return await _ch.invokeMethod<bool>('isIgnoringBatteryOptimizations') ??
          false;
    } catch (_) {
      return false;
    }
  }

  /// Abre el ajuste del sistema para permitirlo. Devuelve true si ya
  /// estaba permitido (no hizo falta abrir nada).
  static Future<bool> requestBatteryExemption() async {
    try {
      return await _ch.invokeMethod<bool>(
              'requestIgnoreBatteryOptimizations') ??
          false;
    } catch (_) {
      return false;
    }
  }
}
