import 'package:flutter_test/flutter_test.dart';
import 'package:mauriexplorer/domain/incoming_open.dart';

IncomingItem _item(String name, {String? mime}) =>
    IncomingItem(path: '/cache/abiertos/$name', name: name, mime: mime);

void main() {
  group('classifyIncoming', () {
    test('PDF por MIME de WhatsApp', () {
      expect(
          classifyIncoming(mime: 'application/pdf', name: 'factura.pdf'),
          IncomingKind.pdf);
    });
    test('PDF por extensión aunque el MIME sea genérico', () {
      expect(
          classifyIncoming(
              mime: 'application/octet-stream', name: 'contrato.PDF'),
          IncomingKind.pdf);
    });
    test('PDF sin extensión pero con MIME', () {
      expect(classifyIncoming(mime: 'application/pdf', name: 'documento'),
          IncomingKind.pdf);
    });
    test('imagen, vídeo, audio y texto por MIME', () {
      expect(classifyIncoming(mime: 'image/jpeg', name: 'IMG_1'),
          IncomingKind.image);
      expect(classifyIncoming(mime: 'video/mp4', name: 'VID_2'),
          IncomingKind.video);
      expect(classifyIncoming(mime: 'audio/ogg', name: 'nota'),
          IncomingKind.audio);
      expect(classifyIncoming(mime: 'text/plain', name: 'nota'),
          IncomingKind.text);
    });
    test('comprimido y APK', () {
      expect(classifyIncoming(mime: 'application/zip', name: 'fotos.zip'),
          IncomingKind.archive);
      expect(
          classifyIncoming(
              mime: 'application/vnd.android.package-archive',
              name: 'app.apk'),
          IncomingKind.apk);
    });
    test('desconocido', () {
      expect(classifyIncoming(mime: null, name: 'datos.bin'),
          IncomingKind.other);
    });
  });

  group('sanitizeIncomingName', () {
    test('quita rutas y separadores', () {
      expect(sanitizeIncomingName('../../etc/evil.pdf'), 'evil.pdf');
      expect(sanitizeIncomingName('carpeta\\doc.pdf'), 'doc.pdf');
    });
    test('añade la extensión del MIME si falta', () {
      expect(sanitizeIncomingName('documento', mime: 'application/pdf'),
          'documento.pdf');
      expect(sanitizeIncomingName('foto', mime: 'image/jpeg'), 'foto.jpg');
    });
    test('respeta la extensión existente', () {
      expect(sanitizeIncomingName('factura.pdf', mime: 'application/pdf'),
          'factura.pdf');
    });
    test('nombre vacío o de puntos', () {
      expect(sanitizeIncomingName(''), 'archivo');
      expect(sanitizeIncomingName('..'), 'archivo');
    });
  });

  group('uniqueFileName / planSaveCopy', () {
    test('sin colisión devuelve el mismo nombre', () {
      expect(uniqueFileName('a.pdf', (_) => false), 'a.pdf');
    });
    test('con colisión añade sufijo sin sobrescribir', () {
      final existing = {'a.pdf', 'a (1).pdf'};
      expect(uniqueFileName('a.pdf', existing.contains), 'a (2).pdf');
    });
    test('sin extensión también numera', () {
      expect(uniqueFileName('datos', (c) => c == 'datos'), 'datos (1)');
    });
    test('planSaveCopy junta carpeta y nombre único', () {
      final dest = planSaveCopy(
        destDir: '/storage/emulated/0/Download/',
        desiredName: 'a.pdf',
        exists: (c) => c == 'a.pdf',
      );
      expect(dest, '/storage/emulated/0/Download/a (1).pdf');
    });
  });

  group('routeIncoming', () {
    test('VIEW de un PDF abre el visor', () {
      expect(
          routeIncoming(
              action: 'view',
              items: [_item('f.pdf', mime: 'application/pdf')]),
          IncomingRoute.viewer);
    });
    test('SEND de un solo PDF también abre el visor', () {
      expect(
          routeIncoming(
              action: 'send',
              items: [_item('f.pdf', mime: 'application/pdf')]),
          IncomingRoute.viewer);
    });
    test('VIEW de un desconocido ofrece guardar', () {
      expect(routeIncoming(action: 'view', items: [_item('x.bin')]),
          IncomingRoute.saveDialog);
    });
    test('SEND de un desconocido queda en Recibidos', () {
      expect(routeIncoming(action: 'send', items: [_item('x.bin')]),
          IncomingRoute.receivedNotice);
    });
    test('varios archivos: aviso de recibidos', () {
      expect(
          routeIncoming(action: 'send', items: [
            _item('a.pdf', mime: 'application/pdf'),
            _item('b.jpg', mime: 'image/jpeg'),
          ]),
          IncomingRoute.receivedNotice);
    });
  });
}
