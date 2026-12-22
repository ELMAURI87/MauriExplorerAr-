// MauriExplorerAr v2.0.26/v2.0.27 — «Vigilar descargas de WhatsApp».
//
// Petición de Mauricio: detectar cuándo descarga un archivo o
// documento de un chat de WhatsApp y que la app le pregunte dónde
// quiere guardarlo. WhatsApp guarda en su carpeta sin preguntar,
// así que se vigilan sus carpetas de medios:
//
// - FileObserver nativo (WhatsAppWatcher.kt) avisa al instante y un
//   escaneo periódico en Dart hace de red de seguridad.
// - Un archivo solo cuenta cuando su tamaño se estabiliza (la
//   descarga terminó), y cada firma se trata una sola vez
//   (registro de vistos persistente).
// - Sin regla: notificación «Guardar en… / Dejar donde está» y
//   diálogo en la app con selector de carpeta completo.
// - Con regla por tipo: se guarda solo (mover o copiar) con aviso
//   discreto. Historial con deshacer del último movimiento.
//
// El motor Flutter vive en caché (v2.0.19) y el servicio en primer
// plano KeepAlive mantiene el proceso: la vigilancia funciona con
// la app cerrada y vuelve sola tras reiniciar el teléfono.
// Nunca se borra nada sin elección expresa de Mauricio.
// Creado por Mauricio Flores.
import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../domain/whatsapp_watch.dart';
import 'keep_alive.dart';
import 'services.dart';

class WhatsAppWatch {
  WhatsAppWatch._();
  static final WhatsAppWatch instance = WhatsAppWatch._();

  static const _native = MethodChannel('mauriexplorer/native');
  static const _control = MethodChannel('mauriexplorer/wa_control');
  static const _events = EventChannel('mauriexplorer/whatsapp_events');

  /// Cambia con cada novedad (pendientes, reglas, historial…).
  final ValueNotifier<int> tick = ValueNotifier(0);

  /// Petición de apertura al tocar la notificación (v2.0.27): la
  /// UI global escucha y navega al diálogo de guardar. Se rellena
  /// tirando del lado nativo (pull con secuencia), nunca empujando
  /// a ciegas: un mensaje de canal perdido ya no deja la petición
  /// en el aire cuando la actividad se recrea.
  final ValueNotifier<WaOpenRequest?> openRequest = ValueNotifier(null);
  int _lastOpenSeq = 0;

  bool on = false;
  bool restored = false;
  String? lastError;

  SeenRegistry _seen = SeenRegistry();
  final List<String> pending = []; // rutas esperando elección
  final Map<String, WaRule> rules = {};
  final List<WaHistoryEntry> history = [];
  int _lastScanMs = 0;
  bool _baselineDone = false;

  Timer? _poll;
  StreamSubscription<dynamic>? _eventSub;
  bool _scanning = false;
  // Candidatos esperando tamaño estable: ruta -> (tamaño, desdeMs)
  final Map<String, (int, int)> _candidates = {};

  void _notify() => tick.value++;

  // ── Arranque ────────────────────────────────────────────────────

  /// Al arrancar el proceso: carga el estado y, si la vigilancia
  /// quedó encendida, la rearma (también tras reiniciar el teléfono
  /// o si el sistema mató el proceso).
  Future<void> restore() async {
    if (restored) return;
    restored = true;
    _registerControl();
    await _load();
    // El lado nativo manda si se apagó con el proceso muerto.
    try {
      final nativeOn =
          await _native.invokeMethod<bool>('waSwitchOn') ?? false;
      if (on && !nativeOn) {
        on = false;
        await _save();
      }
    } catch (_) {}
    if (on) await _arm();
    // Apertura tocando la notificación: se tira de la petición
    // guardada en nativo (vale en frío, con la actividad recreada
    // y con la app ya abierta; la secuencia evita duplicarla).
    await pullOpenRequest();
    _notify();
  }

  void _registerControl() {
    _control.setMethodCallHandler((call) async {
      switch (call.method) {
        case 'waOpen':
          await pullOpenRequest();
          return true;
        case 'waDismissed':
          await _applyDismissed();
          return true;
      }
      return null;
    });
  }

  /// Recoge la petición de apertura que el lado nativo guardó al
  /// tocar la notificación, si hay una nueva. La UI la llama al
  /// arrancar y al volver a primer plano; el canal waOpen solo
  /// avisa de que hay algo que recoger.
  Future<void> pullOpenRequest() async {
    try {
      final r = await _native.invokeMapMethod<String, dynamic>(
          'waTakeOpenRequest');
      if (r == null) return;
      final seq = (r['seq'] as num?)?.toInt() ?? 0;
      if (seq <= _lastOpenSeq) return;
      _lastOpenSeq = seq;
      openRequest.value = WaOpenRequest(seq, r['path'] as String?);
    } catch (_) {}
  }

  /// La UI ya atendió la petición: se limpia para no repetirla.
  void consumeOpenRequest() {
    if (openRequest.value != null) openRequest.value = null;
  }

  /// Vuelve a publicar el aviso de pendientes (p. ej. tras cerrar
  /// el diálogo con «Ahora no»: el pendiente sigue esperando).
  Future<void> repostPendingNotification() => _pushPendingNotification();

  // ── Encender / apagar ───────────────────────────────────────────

  Future<void> setOn(bool value) async {
    on = value;
    try {
      await _native.invokeMethod('waSetSwitch', {'on': value});
    } catch (_) {}
    await _save();
    if (value) {
      await _arm();
    } else {
      await _disarm();
    }
    _notify();
  }

  Future<void> _arm() async {
    await KeepAlive.acquire('whatsapp');
    _eventSub ??= _events.receiveBroadcastStream().listen(
      (_) => _scanSoon(),
      onError: (_) {},
    );
    await _scan(baseline: !_baselineDone);
    _baselineDone = true;
    await _save();
    _schedulePoll();
    _pushServiceText();
  }

  Future<void> _disarm() async {
    _poll?.cancel();
    _poll = null;
    _candidates.clear();
    try {
      await _native.invokeMethod('waStopWatch');
    } catch (_) {}
    await KeepAlive.release('whatsapp');
  }

  /// Texto de la notificación persistente cuando el servidor
  /// explorable está apagado (si está encendido, manda el suyo).
  void _pushServiceText() {
    KeepAlive.updateServerNotification(
      'Vigilando descargas de WhatsApp',
      pending.isEmpty
          ? 'Al descargar un archivo de WhatsApp te preguntaré dónde guardarlo.'
          : '${pending.length} archivo(s) de WhatsApp esperando dónde guardarlos.',
    );
  }

  /// Refresco manual (pull-to-refresh en LOCAL, v2.0.30):
  /// poda pendientes cuyo archivo ya no existe, escanea ahora si
  /// la vigilancia está encendida y avisa a la tarjeta para que
  /// estado y contador queden al día sin buscar ningún botón.
  Future<void> refreshNow() async {
    pending.removeWhere((p) => !File(p).existsSync());
    if (on) {
      await _scan();
      _schedulePoll();
    }
    _notify();
  }

  // ── Escaneo ─────────────────────────────────────────────────────

  void _schedulePoll() {
    _poll?.cancel();
    if (!on) return;
    // Con candidatos en curso se sondea rápido (espera de tamaño
    // estable); en reposo, cada 20 s basta como red de seguridad.
    final fast = _candidates.isNotEmpty;
    _poll = Timer(Duration(seconds: fast ? 4 : 20), () async {
      await _scan();
      _schedulePoll();
    });
  }

  void _scanSoon() {
    if (!on) return;
    Timer(const Duration(milliseconds: 600), () async {
      await _scan();
      _schedulePoll();
    });
  }

  /// Carpetas existentes a vigilar (con un nivel extra en notas de
  /// voz, que WhatsApp ordena por fecha).
  Future<List<String>> watchDirs() async {
    final out = <String>[];
    for (final d in waMediaDirs(primaryRoot)) {
      try {
        if (await Directory(d).exists()) out.add(d);
      } catch (_) {}
    }
    return out;
  }

  Future<List<WaFileSig>> _listCurrent(List<String> dirs) async {
    final out = <WaFileSig>[];
    for (final d in dirs) {
      try {
        await for (final e in Directory(d).list(followLinks: false)) {
          if (e is File) {
            if (!isWaMediaFile(e.path)) continue;
            try {
              final st = await e.stat();
              if (st.size > 0) {
                out.add(WaFileSig(
                    e.path, st.size, st.modified.millisecondsSinceEpoch));
              }
            } catch (_) {}
          } else if (e is Directory) {
            // Un nivel más (notas de voz por fecha, carpetas Sent).
            try {
              await for (final s in e.list(followLinks: false)) {
                if (s is File && isWaMediaFile(s.path)) {
                  try {
                    final st = await s.stat();
                    if (st.size > 0) {
                      out.add(WaFileSig(s.path, st.size,
                          st.modified.millisecondsSinceEpoch));
                    }
                  } catch (_) {}
                }
              }
            } catch (_) {}
          }
        }
      } catch (_) {}
    }
    return out;
  }

  Future<void> _scan({bool baseline = false}) async {
    if (!on || _scanning) return;
    _scanning = true;
    try {
      await _applyDismissed();
      final dirs = await watchDirs();
      try {
        await _native.invokeMethod('waStartWatch', {'dirs': dirs});
      } catch (_) {}
      final current = await _listCurrent(dirs);
      final now = DateTime.now().millisecondsSinceEpoch;

      if (baseline) {
        // Primera activación: todo lo que ya hay cuenta como visto;
        // solo avisará lo que se descargue a partir de ahora.
        for (final sig in current) {
          _seen.markSeen(sig);
        }
        _lastScanMs = now;
        await _save();
        return;
      }

      final fresh = detectNewFiles(current, _seen);
      final ready = <WaFileSig>[];
      final currentPaths = {for (final s in current) s.path: s};
      for (final sig in fresh) {
        // Tras un reinicio del proceso, lo anterior al último
        // escaneo ya se trató o era viejo: solo cuenta lo nuevo
        // desde entonces (con margen de 1 min por relojes).
        if (sig.modifiedMs < _lastScanMs - 60000 &&
            _candidates[sig.path] == null) {
          _seen.markSeen(sig);
          continue;
        }
        final cand = _candidates[sig.path];
        if (cand == null || cand.$1 != sig.size) {
          _candidates[sig.path] = (sig.size, now);
        } else if (now - cand.$2 >= 3500) {
          ready.add(sig);
          _candidates.remove(sig.path);
        }
      }
      // Candidatos cuyo archivo desapareció o ya se trató.
      _candidates.removeWhere((p, _) => !currentPaths.containsKey(p));

      for (final sig in ready) {
        await _processNew(sig);
      }
      _lastScanMs = now;
      await _save();
      if (ready.isNotEmpty) _notify();
    } catch (e) {
      lastError = '$e';
    } finally {
      _scanning = false;
    }
  }

  Future<void> _processNew(WaFileSig sig) async {
    final rule = resolveRule(rules, sig.ext);
    if (rule.save) {
      await _applySave(sig.path, rule.destDir,
          move: rule.move, byRule: true);
      return;
    }
    if (!pending.contains(sig.path)) pending.add(sig.path);
    await _pushPendingNotification();
    _pushServiceText();
  }

  Future<void> _pushPendingNotification() async {
    try {
      await _native.invokeMethod('waNotifyPending', {
        'count': pending.length,
        'name': pending.isEmpty ? '' : pending.first.split('/').last,
        'paths': List<String>.of(pending),
      });
    } catch (_) {}
  }

  /// «Dejar donde está» tocado en la notificación.
  Future<void> _applyDismissed() async {
    List<String> dismissed = const [];
    try {
      dismissed = (await _native.invokeMethod<List>('waDismissed'))
              ?.cast<String>() ??
          const [];
    } catch (_) {}
    if (dismissed.isEmpty) return;
    for (final p in dismissed) {
      await _leave(p, notify: false);
    }
    await _pushPendingNotification();
    _pushServiceText();
    _notify();
  }

  // ── Acciones ────────────────────────────────────────────────────

  /// Guarda [path] en [destDir] (mover o copiar), registra el
  /// historial y lo marca como tratado. Devuelve la ruta final.
  Future<String> _applySave(String path, String destDir,
      {required bool move, bool byRule = false}) async {
    final sig = await _sigOf(path);
    final dest = move
        ? await moveEntity(path, destDir)
        : await copyEntity(path, destDir);
    if (move) await Favorites.remap(path, dest);
    pending.remove(path);
    if (sig != null) _seen.markSeen(sig);
    // La copia que queda en WhatsApp también queda vista.
    final after = await _sigOf(path);
    if (after != null) _seen.markSeen(after);
    _addHistory(WaHistoryEntry(
      origin: path,
      dest: dest,
      move: move,
      atMs: DateTime.now().millisecondsSinceEpoch,
    ));
    await _save();
    await _pushPendingNotification();
    _pushServiceText();
    if (byRule) {
      try {
        await _native.invokeMethod('waNotifySaved', {
          'text': '«${path.split('/').last}» guardado en '
              '${destDir.split('/').last} (${move ? 'movido' : 'copiado'}).',
        });
      } catch (_) {}
    }
    _notify();
    return dest;
  }

  /// Guardar desde el diálogo; si [remember], crea la regla del tipo.
  Future<String> saveFromDialog(String path, String destDir,
      {required bool move, bool remember = false}) async {
    if (remember) {
      final ext = path.split('.').last.toLowerCase();
      rules[ext] = WaRule(save: true, destDir: destDir, move: move);
    }
    return _applySave(path, destDir, move: move);
  }

  /// «Dejar donde está»: no se toca el archivo, solo se marca.
  Future<void> _leave(String path, {bool notify = true}) async {
    pending.remove(path);
    final sig = await _sigOf(path);
    if (sig != null) _seen.markSeen(sig);
    _addHistory(WaHistoryEntry(
      origin: path,
      dest: path,
      move: false,
      left: true,
      atMs: DateTime.now().millisecondsSinceEpoch,
    ));
    await _save();
    if (notify) {
      await _pushPendingNotification();
      _pushServiceText();
      _notify();
    }
  }

  Future<void> leave(String path) => _leave(path);

  /// Deshace el último movimiento si el archivo sigue en su destino:
  /// vuelve a su carpeta de WhatsApp (marcado como visto para que
  /// no vuelva a avisar).
  Future<bool> undoLast() async {
    final entry = lastUndoable(
        history, (p) => File(p).existsSync());
    if (entry == null) return false;
    final originDir = File(entry.origin).parent.path;
    await Directory(originDir).create(recursive: true);
    final back = await moveEntity(entry.dest, originDir);
    await Favorites.remap(entry.dest, back);
    final sig = await _sigOf(back);
    if (sig != null) _seen.markSeen(sig);
    final i = history.indexOf(entry);
    history[i] = entry.markUndone();
    await _save();
    _notify();
    return true;
  }

  WaHistoryEntry? get undoable =>
      lastUndoable(history, (p) => File(p).existsSync());

  Future<void> setRule(String ext, WaRule rule) async {
    if (rule.save) {
      rules[ext.toLowerCase()] = rule;
    } else {
      rules.remove(ext.toLowerCase());
    }
    await _save();
    _notify();
  }

  Future<WaFileSig?> _sigOf(String path) async {
    try {
      final st = await File(path).stat();
      if (st.type == FileSystemEntityType.notFound) return null;
      return WaFileSig(path, st.size, st.modified.millisecondsSinceEpoch);
    } catch (_) {
      return null;
    }
  }

  void _addHistory(WaHistoryEntry e) {
    history.add(e);
    while (history.length > 100) {
      history.removeAt(0);
    }
  }

  // ── Persistencia ────────────────────────────────────────────────

  Future<void> _load() async {
    try {
      final s = await Store.load();
      on = s['waWatchOn'] == true;
      _baselineDone = s['waBaseline'] == true;
      _lastScanMs = (s['waLastScanMs'] as num?)?.toInt() ?? 0;
      _seen = SeenRegistry(
          (s['waSeen'] as List? ?? []).map((e) => '$e'));
      pending
        ..clear()
        ..addAll((s['waPending'] as List? ?? []).map((e) => '$e'));
      rules.clear();
      final r = s['waRules'];
      if (r is Map) {
        r.forEach((k, v) {
          if (v is Map) {
            rules['$k'] =
                WaRule.fromJson(Map<String, dynamic>.from(v));
          }
        });
      }
      history
        ..clear()
        ..addAll((s['waHistory'] as List? ?? [])
            .whereType<Map>()
            .map((e) =>
                WaHistoryEntry.fromJson(Map<String, dynamic>.from(e))));
      // Pendientes cuyo archivo ya no existe: fuera.
      pending.removeWhere((p) => !File(p).existsSync());
    } catch (_) {}
  }

  Future<void> _save() async {
    try {
      await Store.update((s) {
        s['waWatchOn'] = on;
        s['waBaseline'] = _baselineDone;
        s['waLastScanMs'] = _lastScanMs;
        s['waSeen'] = _seen.toJson();
        s['waPending'] = List<String>.of(pending);
        s['waRules'] = {
          for (final e in rules.entries) e.key: e.value.toJson()
        };
        s['waHistory'] = history.map((e) => e.toJson()).toList();
      });
    } catch (_) {}
  }
}
