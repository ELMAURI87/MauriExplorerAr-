// Miniaturas reales (v2.0.8): vídeo (fotograma), PDF (primera página),
// documentos Office (miniatura incrustada), audio (carátula) e imágenes.
// Caché en memoria + disco nativo; máximo 4 generaciones a la vez para
// no frenar el scroll. Si no hay miniatura, icono 3D de siempre.
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../data/services.dart';
import '../domain/models.dart';
import 'theme.dart';

const _thumbExts = {
  ...videoExts, 'pdf', 'doc', 'docx', 'xls', 'xlsx', 'ppt', 'pptx',
  'odt', 'ods', 'odp', 'epub', ...audioExts, 'apk',
};

class _ThumbCache {
  static final _mem = <String, Uint8List?>{};
  static final _pending = <String, Future<Uint8List?>>{};
  static int _running = 0;
  static final _waiters = <Completer<void>>[];

  static final _done = <String, Future<Uint8List?>>{};

  static Future<Uint8List?> get(String path, int modifiedMs, int size) {
    final key = '$path|$modifiedMs|$size';
    // Misma instancia siempre: un Future.value nuevo en cada build
    // re-suscribía el FutureBuilder de cada miniatura visible.
    if (_mem.containsKey(key)) {
      return _done.putIfAbsent(key, () => Future.value(_mem[key]));
    }
    return _pending.putIfAbsent(key, () async {
      while (_running >= 4) {
        final c = Completer<void>();
        _waiters.add(c);
        await c.future;
      }
      _running++;
      try {
        final bytes = await Native.thumbnail(path);
        if (_mem.length > 300) _mem.remove(_mem.keys.first);
        _mem[key] = bytes;
        return bytes;
      } catch (_) {
        _mem[key] = null;
        return null;
      } finally {
        _running--;
        _pending.remove(key);
        if (_waiters.isNotEmpty) _waiters.removeAt(0).complete();
      }
    });
  }
}

/// Miniatura real de [path] o icono 3D si no se puede generar.
class FileThumb extends StatelessWidget {
  final String path;
  final String name;
  final String ext;
  final bool isDir;
  final int sizeBytes;
  final int modifiedMs;
  final double size;
  const FileThumb({
    super.key,
    required this.path,
    required this.name,
    required this.ext,
    this.isDir = false,
    this.sizeBytes = 0,
    this.modifiedMs = 0,
    this.size = 52,
  });

  Widget get _fallback =>
      FileIcon3D(name: name, ext: ext, isDir: isDir, size: size);

  @override
  Widget build(BuildContext context) {
    if (isDir) return _fallback;
    if (imageExts.contains(ext)) {
      return ClipRRect(
        borderRadius: BorderRadius.circular(10),
        child: Image.file(File(path),
            width: size, height: size, fit: BoxFit.cover,
            cacheWidth: (size * 3).round(),
            errorBuilder: (_, __, ___) => _fallback),
      );
    }
    if (!_thumbExts.contains(ext)) return _fallback;
    return FutureBuilder<Uint8List?>(
      future: _ThumbCache.get(path, modifiedMs, sizeBytes),
      builder: (_, snap) {
        final bytes = snap.data;
        if (bytes == null || bytes.isEmpty) return _fallback;
        return Stack(children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(10),
            child: Image.memory(bytes,
                width: size, height: size, fit: BoxFit.cover,
                cacheWidth: (size * 3).round(),
                errorBuilder: (_, __, ___) => _fallback),
          ),
          if (videoExts.contains(ext))
            Positioned(
              right: 2, bottom: 2,
              child: Container(
                decoration: const BoxDecoration(
                    color: Colors.black54, shape: BoxShape.circle),
                child: const Icon(Icons.play_arrow,
                    color: Colors.white, size: 16),
              ),
            ),
        ]);
      },
    );
  }
}
