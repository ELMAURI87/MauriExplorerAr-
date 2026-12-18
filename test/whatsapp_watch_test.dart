// Pruebas v2.0.26: «Vigilar descargas de WhatsApp».
// Petición de Mauricio: detectar cuándo descarga un archivo o
// documento de un chat de WhatsApp y que la app le pregunte dónde
// guardarlo. Aquí se prueba la lógica pura: detección una sola
// vez, reglas por tipo, historial/deshacer y filtros de carpetas.
import 'package:flutter_test/flutter_test.dart';
import 'package:mauriexplorer/domain/whatsapp_watch.dart';

WaFileSig _sig(String name, {int size = 100, int ms = 1000}) =>
    WaFileSig('/wa/$name', size, ms);

void main() {
  group('detectNewFiles', () {
    test('un archivo nuevo se detecta una sola vez', () {
      final seen = SeenRegistry();
      final doc = _sig('contrato.pdf');
      expect(detectNewFiles([doc], seen), [doc]);
      seen.markSeen(doc);
      // Segundo escaneo con el mismo archivo: ya no es nuevo.
      expect(detectNewFiles([doc], seen), isEmpty);
    });

    test('misma ruta con otro tamaño/fecha vuelve a ser nuevo', () {
      final seen = SeenRegistry()..markSeen(_sig('foto.jpg', size: 50));
      final again = _sig('foto.jpg', size: 80, ms: 2000);
      expect(detectNewFiles([again], seen), [again]);
    });

    test('varios nuevos a la vez, los vistos fuera', () {
      final seen = SeenRegistry()..markSeen(_sig('a.pdf'));
      final out = detectNewFiles(
          [_sig('a.pdf'), _sig('b.mp4'), _sig('c.opus')], seen);
      expect(out.map((s) => s.name), ['b.mp4', 'c.opus']);
    });

    test('el registro se poda al superar el tope', () {
      final seen = SeenRegistry();
      for (var i = 0; i < 10; i++) {
        seen.markSeen(_sig('f$i.txt'), cap: 5);
      }
      expect(seen.length, 5);
      expect(seen.isSeen(_sig('f9.txt')), isTrue);
      expect(seen.isSeen(_sig('f0.txt')), isFalse);
    });

    test('la firma sobrevive al viaje por JSON', () {
      final sig = _sig('informe final.pdf', size: 12345, ms: 999);
      final back = WaFileSig.fromKey(sig.key);
      expect(back?.path, sig.path);
      expect(back?.size, 12345);
      expect(back?.modifiedMs, 999);
      expect(back?.ext, 'pdf');
    });
  });

  group('reglas por tipo', () {
    test('sin regla se pregunta siempre', () {
      final r = resolveRule(const {}, 'pdf');
      expect(r.save, isFalse);
    });

    test('regla guardada: guarda sola en su carpeta', () {
      final rules = {
        'pdf': const WaRule(save: true, destDir: '/docs', move: true)
      };
      final r = resolveRule(rules, 'PDF');
      expect(r.save, isTrue);
      expect(r.destDir, '/docs');
      expect(r.move, isTrue);
    });

    test('regla de guardar sin carpeta no vale: pregunta', () {
      final rules = {'zip': const WaRule(save: true, destDir: '')};
      expect(resolveRule(rules, 'zip').save, isFalse);
    });

    test('la regla sobrevive al viaje por JSON', () {
      const rule = WaRule(save: true, destDir: '/fotos', move: false);
      final back = WaRule.fromJson(rule.toJson());
      expect(back.save, isTrue);
      expect(back.destDir, '/fotos');
      expect(back.move, isFalse);
    });
  });

  group('historial y deshacer', () {
    WaHistoryEntry entry(
            {bool move = true, bool left = false, bool undone = false}) =>
        WaHistoryEntry(
          origin: '/wa/doc.pdf',
          dest: left ? '/wa/doc.pdf' : '/docs/doc.pdf',
          move: move,
          left: left,
          atMs: 1,
          undone: undone,
        );

    test('un movimiento con el archivo en su destino se deshace', () {
      expect(canUndo(entry(), true), isTrue);
      expect(canUndo(entry(), false), isFalse); // ya no está ahí
    });

    test('copiar, dejar y ya deshecho no se deshacen', () {
      expect(canUndo(entry(move: false), true), isFalse);
      expect(canUndo(entry(left: true), true), isFalse);
      expect(canUndo(entry(undone: true), true), isFalse);
    });

    test('lastUndoable devuelve el movimiento más reciente válido', () {
      final old = WaHistoryEntry(
          origin: '/wa/a.pdf', dest: '/docs/a.pdf', move: true, atMs: 1);
      final gone = WaHistoryEntry(
          origin: '/wa/b.pdf', dest: '/docs/b.pdf', move: true, atMs: 2);
      final copy = WaHistoryEntry(
          origin: '/wa/c.pdf', dest: '/docs/c.pdf', move: false, atMs: 3);
      final out = lastUndoable(
          [old, gone, copy], (p) => p == '/docs/a.pdf');
      expect(out?.name, 'a.pdf');
    });

    test('la entrada sobrevive al viaje por JSON', () {
      final e = entry();
      final back = WaHistoryEntry.fromJson(e.toJson());
      expect(back.origin, e.origin);
      expect(back.dest, e.dest);
      expect(back.move, isTrue);
      expect(back.markUndone().undone, isTrue);
    });
  });

  group('carpetas y filtros', () {
    test('waMediaDirs incluye documentos, Business y la ruta antigua', () {
      final dirs = waMediaDirs('/storage/emulated/0');
      expect(
          dirs,
          contains(
              '/storage/emulated/0/Android/media/com.whatsapp/WhatsApp/Media/WhatsApp Documents'));
      expect(
          dirs,
          contains(
              '/storage/emulated/0/Android/media/com.whatsapp.w4b/WhatsApp Business/Media/WhatsApp Documents'));
      expect(dirs, contains('/storage/emulated/0/WhatsApp/Media/WhatsApp Voice Notes'));
    });

    test('isWaMediaFile deja pasar documentos y filtra basura', () {
      expect(isWaMediaFile('/wa/WhatsApp Documents/contrato.pdf'), isTrue);
      expect(isWaMediaFile('/wa/WhatsApp Images/IMG-1.jpg'), isTrue);
      expect(isWaMediaFile('/wa/.nomedia'), isFalse);
      expect(isWaMediaFile('/wa/.thumbnails/thumb.jpg'), isFalse);
      expect(isWaMediaFile('/wa/WhatsApp Video/clip.mp4.tmp'), isFalse);
      expect(isWaMediaFile('/wa/WhatsApp Documents/.oculto.pdf'), isFalse);
    });

    test('etiquetas de tipo en español', () {
      expect(waTypeLabel('pdf'), 'Documento PDF');
      expect(waTypeLabel('jpg'), 'Imagen');
      expect(waTypeLabel('opus'), 'Audio');
      expect(waTypeLabel('zip'), 'Comprimido');
      expect(waTypeLabel('apk'), 'Aplicación APK');
      expect(waTypeLabel(''), 'Archivo');
    });
  });

  // Regresión v2.0.27: tocar la notificación abría la app sin
  // diálogo. La petición de apertura ahora señala el archivo y
  // se resuelve así: con archivo pendiente, diálogo para ese
  // archivo primero; sin archivo, lista de pendientes.
  group('resolveWaOpenPaths (apertura desde la notificación)', () {
    const pending = ['/wa/a.pdf', '/wa/b.jpg', '/wa/c.mp4'];

    test('con archivo señalado: diálogo para ese primero y el resto detrás',
        () {
      final out = resolveWaOpenPaths(const WaOpenRequest(3, '/wa/b.jpg'), pending);
      expect(out, ['/wa/b.jpg', '/wa/a.pdf', '/wa/c.mp4']);
    });

    test('sin archivo señalado: lista de pendientes (null)', () {
      expect(resolveWaOpenPaths(const WaOpenRequest(4, null), pending), isNull);
    });

    test('archivo señalado ya tratado: lista, sin diálogo fantasma', () {
      expect(
          resolveWaOpenPaths(const WaOpenRequest(5, '/wa/ya-no.pdf'), pending),
          isNull);
    });

    test('sin pendientes: nada que tratar', () {
      expect(resolveWaOpenPaths(const WaOpenRequest(6, '/wa/a.pdf'), const []),
          isNull);
    });
  });
}
