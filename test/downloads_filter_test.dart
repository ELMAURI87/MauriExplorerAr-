// Pruebas v2.0.25: «Ocultar carpetas» en Descargas.
// Petición de Mauricio: en Descargas la vista se muestra tal cual,
// con una opción para ocultar las carpetas; al marcarla solo se ven
// archivos y al desmarcarla las carpetas vuelven a mostrarse.
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:mauriexplorer/domain/models.dart';
import 'package:mauriexplorer/domain/downloads_filter.dart';
import 'package:mauriexplorer/data/services.dart';

FileItem _file(String name) => FileItem.raw(File('/dl/$name'),
    size: 10, modified: DateTime(2026, 12, 15));
FileItem _dir(String name) => FileItem.raw(Directory('/dl/$name'),
    size: 0, modified: DateTime(2026, 12, 15));

void main() {
  group('visibleWithHideFolders', () {
    final mixed = [
      _dir('WhatsApp'),
      _file('foto.jpg'),
      _dir('Telegram'),
      _file('app.apk'),
      _file('nota.txt'),
    ];

    test('desactivado: se ve todo, carpetas y archivos en su orden', () {
      final out = visibleWithHideFolders(mixed, false);
      expect(out.map((e) => e.name),
          ['WhatsApp', 'foto.jpg', 'Telegram', 'app.apk', 'nota.txt']);
    });

    test('activado: solo archivos, sin tocar la lista original', () {
      final out = visibleWithHideFolders(mixed, true);
      expect(out.map((e) => e.name), ['foto.jpg', 'app.apk', 'nota.txt']);
      expect(out.any((e) => e.isDir), isFalse);
      // La lista de origen no se modifica (nada se borra ni se mueve).
      expect(mixed.length, 5);
    });

    test('activado con solo carpetas: lista vacía y contador correcto', () {
      final onlyDirs = [_dir('A'), _dir('B'), _dir('C')];
      expect(visibleWithHideFolders(onlyDirs, true), isEmpty);
      expect(hiddenFolderCount(onlyDirs, true), 3);
    });

    test('contador de ocultas: 0 con el filtro desactivado', () {
      expect(hiddenFolderCount(mixed, true), 2);
      expect(hiddenFolderCount(mixed, false), 0);
      expect(hiddenFolderCount([_file('a.txt')], true), 0);
    });
  });

  group('isDownloadsPath', () {
    const roots = ['/storage/emulated/0', '/storage/1234-ABCD'];

    test('la carpeta Download y sus subcarpetas cuentan', () {
      expect(isDownloadsPath('/storage/emulated/0/Download', roots), isTrue);
      expect(isDownloadsPath('/storage/emulated/0/Download/WhatsApp', roots),
          isTrue);
      expect(
          isDownloadsPath('/storage/emulated/0/Download/a/b/c', roots), isTrue);
      expect(isDownloadsPath('/storage/1234-ABCD/Download', roots), isTrue);
    });

    test('fuera de Descargas no cuenta', () {
      expect(isDownloadsPath('/storage/emulated/0', roots), isFalse);
      expect(isDownloadsPath('/storage/emulated/0/DCIM', roots), isFalse);
      expect(isDownloadsPath('/storage/emulated/0/DownloadX', roots), isFalse);
      expect(isDownloadsPath('/storage/emulated/0/Documents/Download', roots),
          isFalse);
    });

    test('barra final y barras dobles no rompen la detección', () {
      expect(isDownloadsPath('/storage/emulated/0/Download/', roots), isTrue);
      expect(isDownloadsPath('/storage/emulated/0//Download//sub', roots),
          isTrue);
    });
  });

  group('preferencia guardada', () {
    late Directory tmp;
    late String oldRoot;
    setUp(() async {
      oldRoot = primaryRoot;
      tmp = await Directory.systemTemp.createTemp('mauri_dl_test');
      primaryRoot = tmp.path;
    });
    tearDown(() async {
      primaryRoot = oldRoot;
      try {
        await tmp.delete(recursive: true);
      } catch (_) {}
    });

    test('downloadsHideFolders persiste entre lecturas del Store', () async {
      // Sin preferencia guardada: desactivado por defecto.
      var s = await Store.load();
      expect(s['downloadsHideFolders'] == true, isFalse);
      await Store.update((m) {
        m['downloadsHideFolders'] = true;
      });
      s = await Store.load();
      expect(s['downloadsHideFolders'], isTrue);
      await Store.update((m) {
        m['downloadsHideFolders'] = false;
      });
      s = await Store.load();
      expect(s['downloadsHideFolders'], isFalse);
    });
  });
}
