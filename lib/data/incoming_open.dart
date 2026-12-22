import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../domain/incoming_open.dart';
import '../domain/apk_install.dart';
import 'services.dart';

/// Apertura de archivos desde otra app (v2.0.28): Mauricio toca
/// un PDF en WhatsApp, elige MauriExplorerAr en el menú nativo
/// «Abrir con» y la app lo abre en su visor con «Guardar en…».
///
/// Mismo patrón que la apertura desde la notificación de
/// WhatsApp (v2.0.27): el lado nativo guarda la petición con
/// secuencia y Dart la recoge (pull) al arrancar, al volver a
/// primer plano y cuando el canal incomingOpen avisa. Así la
/// apertura funciona con la app cerrada, en segundo plano o
/// abierta en cualquier pantalla, y un aviso de canal perdido
/// no deja la petición en el aire.
class IncomingRequest {
  final int seq;
  final String action; // 'view' | 'send'
  final List<IncomingItem> items;

  /// Error legible si la copia entrante falló en nativo (v2.0.30):
  /// se enseña en un diálogo con Volver en vez de abrir la app
  /// en blanco o sin hacer nada.
  final String? error;
  const IncomingRequest(this.seq, this.action, this.items, {this.error});
}

class IncomingOpen {
  IncomingOpen._();
  static final IncomingOpen instance = IncomingOpen._();

  static const _control = MethodChannel('mauriexplorer/incoming_control');

  /// Petición pendiente de atender por la UI (null si ninguna).
  final ValueNotifier<IncomingRequest?> request = ValueNotifier(null);
  final IncomingSeqGate _gate = IncomingSeqGate();
  bool _registered = false;

  void register() {
    if (_registered) return;
    _registered = true;
    _control.setMethodCallHandler((call) async {
      if (call.method == 'incomingOpen') {
        await pull();
        return true;
      }
      return null;
    });
    pull();
  }

  Future<void> pull() async {
    final r = await Native.takeIncomingOpen();
    if (r == null) return;
    final seq = (r['seq'] as num?)?.toInt() ?? 0;
    // Una sola vez por secuencia, aunque el aviso del canal y la
    // recogida al reanudar lleguen a la vez o se repita la
    // apertura con la actividad destruida (v2.0.30).
    if (!_gate.accept(seq)) return;
    final items = ((r['items'] as List?) ?? [])
        .map((e) => IncomingItem.fromMap(Map<String, dynamic>.from(e as Map)))
        .where((i) => i.path.isNotEmpty)
        .toList();
    final error = r['error'] as String?;
    if (items.isEmpty && (error == null || error.isEmpty)) return;
    request.value = IncomingRequest(
        seq, r['action'] as String? ?? 'view', items,
        error: error);
  }

  /// La UI ya atendió la petición: se limpia para no repetirla.
  void consume() {
    if (request.value != null) request.value = null;
  }
}

/// Copia por streaming con progreso (no carga archivos grandes
/// enteros en memoria). Devuelve los bytes copiados.
Future<int> copyFileStreaming(File src, File dst,
    {void Function(int copied, int total)? onProgress}) async {
  final total = await src.length();
  final sink = dst.openWrite();
  var copied = 0;
  try {
    await for (final chunk in src.openRead()) {
      sink.add(chunk);
      copied += chunk.length;
      onProgress?.call(copied, total);
    }
    await sink.flush();
  } finally {
    await sink.close();
  }
  return copied;
}
