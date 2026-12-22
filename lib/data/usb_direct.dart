import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../domain/usb_direct.dart';
import 'services.dart' show primaryRoot;

export '../domain/usb_direct.dart';

/// USB directa (v2.0.31): MauriExplorerAr lee la memoria del
/// puerto C ella misma (FAT32, exFAT y NTFS, lectura y
/// escritura), monte o no Android la unidad y sin formatear.
/// Mauricio tiene memorias con los tres formatos y quiere que
/// las detecte «sea como sea».
class UsbDirectEntry {
  final String name;
  final bool dir;
  final int size;
  final int modifiedMs;
  const UsbDirectEntry(this.name, this.dir, this.size, this.modifiedMs);

  factory UsbDirectEntry.fromMap(Map<String, dynamic> m) => UsbDirectEntry(
        m['name'] as String? ?? '',
        m['dir'] as bool? ?? false,
        (m['size'] as num?)?.toInt() ?? 0,
        (m['modifiedMs'] as num?)?.toInt() ?? 0,
      );
}

class UsbDirectResult {
  final bool ok;
  final String? message;
  final String? diagnostic;
  final bool needsPermission;
  final bool needsPartition;
  final List<UsbPartition> partitions;
  final List<UsbDirectEntry> entries;
  final String? path;
  final int? size;

  const UsbDirectResult({
    required this.ok,
    this.message,
    this.diagnostic,
    this.needsPermission = false,
    this.needsPartition = false,
    this.partitions = const [],
    this.entries = const [],
    this.path,
    this.size,
  });

  factory UsbDirectResult.fromMap(Map<String, dynamic>? m) {
    if (m == null) {
      return const UsbDirectResult(
          ok: false, message: 'La USB no respondió. Vuelve a abrirla.');
    }
    return UsbDirectResult(
      ok: m['ok'] as bool? ?? false,
      message: m['message'] as String?,
      diagnostic: m['diagnostic'] as String?,
      needsPermission: m['needsPermission'] as bool? ?? false,
      needsPartition: m['needsPartition'] as bool? ?? false,
      partitions: ((m['partitions'] as List?) ?? [])
          .map((e) =>
              UsbPartition.fromMap(Map<String, dynamic>.from(e as Map)))
          .toList(),
      entries: ((m['entries'] as List?) ?? [])
          .map((e) =>
              UsbDirectEntry.fromMap(Map<String, dynamic>.from(e as Map)))
          .toList(),
      path: m['path'] as String?,
      size: (m['size'] as num?)?.toInt(),
    );
  }
}

class UsbDirect {
  static const _channel = MethodChannel('mauriexplorer/native');
  static const _events = EventChannel('mauriexplorer/usb_direct');

  /// Estado abierto/cerrado para LOCAL y el selector de destino.
  /// Al desconectar vuelve a cerrado sin capacidad vieja.
  static final ValueNotifier<UsbDirectState> state =
      ValueNotifier(UsbDirectState.closed);

  static Stream<Map<String, dynamic>>? _eventStream;
  static Stream<Map<String, dynamic>> get events => _eventStream ??=
      _events.receiveBroadcastStream().map((e) {
        final map = Map<String, dynamic>.from(e as Map);
        if (map['type'] == 'usbDetached') {
          state.value = state.value.onDetached();
        } else if (map['state'] is Map) {
          _applyState(Map<String, dynamic>.from(map['state'] as Map));
        }
        return map;
      }).asBroadcastStream();

  static void _applyState(Map<String, dynamic> m) {
    state.value = UsbDirectState(
      open: m['open'] as bool? ?? false,
      deviceName: m['deviceName'] as String? ?? '',
      fs: usbFsKindFromName(m['fs'] as String? ?? 'unknown'),
      totalBytes: (m['totalBytes'] as num?)?.toInt() ?? 0,
      freeBytes: (m['freeBytes'] as num?)?.toInt() ?? 0,
    );
  }

  static Future<UsbDirectResult> _call(
      String method, Map<String, dynamic> args) async {
    try {
      final r = await _channel.invokeMapMethod<String, dynamic>(method, args);
      if (r != null && r['state'] is Map) {
        _applyState(Map<String, dynamic>.from(r['state'] as Map));
      }
      return UsbDirectResult.fromMap(r);
    } on PlatformException catch (e) {
      return UsbDirectResult(
          ok: false,
          message: e.message ??
              'No se pudo completar la operación en la USB.');
    } catch (_) {
      return const UsbDirectResult(
          ok: false,
          message: 'No se pudo completar la operación en la USB. '
              'Comprueba que sigue conectada al puerto C.');
    }
  }

  /// Abre la USB directamente: pide el permiso del sistema si
  /// falta y espera la respuesta antes de reintentar una vez.
  static Future<UsbDirectResult> open(String? deviceId) async {
    var result = await _call('usbDirectOpen', {'deviceId': deviceId});
    if (result.needsPermission) {
      final granted = await events
          .where((e) => e['type'] == 'usbPermission')
          .map((e) => e['granted'] as bool? ?? false)
          .first
          .timeout(const Duration(minutes: 2), onTimeout: () => false);
      if (!granted) {
        return const UsbDirectResult(
            ok: false,
            message: 'Sin el permiso de Android no puedo leer la USB '
                'directamente. Toca la tarjeta otra vez y acepta el '
                'aviso del sistema.');
      }
      result = await _call('usbDirectOpen', {'deviceId': deviceId});
    }
    return result;
  }

  static Future<UsbDirectResult> selectPartition(int index) =>
      _call('usbDirectSelect', {'index': index});

  static Future<UsbDirectResult> list(String path) =>
      _call('usbDirectList', {'path': path});

  static Future<UsbDirectResult> copyOut(String path, String destPath) =>
      _call('usbDirectCopyOut', {'path': path, 'destPath': destPath});

  /// Copia un archivo de la USB a la caché del teléfono para
  /// abrirlo con los visores, el instalador o Compartir.
  static Future<UsbDirectResult> copyOutToCache(String path) {
    final name = path.split('/').last;
    return copyOut(
        path, '$primaryRoot/.MauriExplorerAr/cache-usb/$name');
  }

  static Future<UsbDirectResult> copyIn(String srcPath, String destDir) =>
      _call('usbDirectCopyIn', {'srcPath': srcPath, 'destDir': destDir});

  static Future<UsbDirectResult> mkdir(String path) =>
      _call('usbDirectMkdir', {'path': path});

  static Future<UsbDirectResult> rename(String from, String to) =>
      _call('usbDirectRename', {'from': from, 'to': to});

  static Future<UsbDirectResult> delete(String path) =>
      _call('usbDirectDelete', {'path': path});

  static Future<void> cancel() async {
    try {
      await _channel.invokeMethod('usbDirectCancel');
    } catch (_) {}
  }

  static Future<void> close() async {
    await _call('usbDirectClose', {});
    state.value = UsbDirectState.closed;
  }

  static Future<void> refreshState() async {
    await _call('usbDirectState', {});
  }
}
