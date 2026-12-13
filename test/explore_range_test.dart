// Prueba de protocolo v2.0.22: simula el streaming por rangos del
// anfitrión (marcos 'media', recorte de rangos, contrapresión
// range-ack) contra las funciones reales de network.dart.
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:mauriexplorer/ui/network.dart';

void main() {
  group('exploreMimeFor', () {
    test('tipos reproducibles en el navegador', () {
      expect(exploreMimeFor('video.mp4'), 'video/mp4');
      expect(exploreMimeFor('cancion.MP3'), 'audio/mpeg');
      expect(exploreMimeFor('foto.jpg'), 'image/jpeg');
      expect(exploreMimeFor('doc.pdf'), 'application/pdf');
      expect(exploreMimeFor('raro.xyz'), 'application/octet-stream');
      expect(exploreMimeFor('sin_extension'), 'application/octet-stream');
    });
  });

  group('buildRangeFrame', () {
    test('cabecera BE: 4 bytes id + 8 bytes offset + payload', () {
      final payload = Uint8List.fromList([1, 2, 3, 4, 5]);
      final frame = buildRangeFrame(0x01020304, 0x05060708090a0b0c, payload);
      expect(frame.length, 12 + 5);
      final bd = ByteData.view(frame.buffer);
      expect(bd.getUint32(0, Endian.big), 0x01020304);
      expect(bd.getUint64(4, Endian.big), 0x05060708090a0b0c);
      expect(frame.sublist(12), payload);
    });
  });

  group('clampExploreRange', () {
    test('recorta al tamaño real', () {
      expect(clampExploreRange(100, 0, null), (start: 0, length: 100));
      expect(clampExploreRange(100, 90, 50), (start: 90, length: 10));
      expect(clampExploreRange(100, 150, 10), (start: 100, length: 0));
      expect(clampExploreRange(100, -5, 10), (start: 0, length: 10));
      expect(clampExploreRange(100, 10, 0), (start: 10, length: 90));
    });
  });

  group('rangeAckedBytes / rangeShouldPause', () {
    test('acepta received como bytes del rango o offset absoluto', () {
      // Bytes del rango
      expect(
          rangeAckedBytes(received: 500, startOffset: 1000, sentBytes: 800),
          500);
      // Offset absoluto (received > sentBytes): 1800-1000=800
      expect(
          rangeAckedBytes(received: 1800, startOffset: 1000, sentBytes: 800),
          800);
      // Nunca más de lo enviado
      expect(
          rangeAckedBytes(received: 99999, startOffset: 0, sentBytes: 800),
          800);
    });
    test('pausa solo con más de 4 MB sin confirmar', () {
      expect(rangeShouldPause(4 * 1024 * 1024, 0), isFalse);
      expect(rangeShouldPause(4 * 1024 * 1024 + 1, 0), isTrue);
      expect(rangeShouldPause(10 * 1024 * 1024, 9 * 1024 * 1024), isFalse);
    });
  });

  group('simulación de invitado: rango completo', () {
    test('reensambla el archivo desde los marcos media', () {
      // Archivo simulado de 200 KB con patrón verificable.
      final data = Uint8List.fromList(
          List.generate(200 * 1024, (i) => (i * 31 + 7) % 256));
      const id = 42;
      final r = clampExploreRange(data.length, 1000, 150 * 1024);
      expect(r.start, 1000);
      expect(r.length, 150 * 1024);

      // Anfitrión: trozos ≤64 KB con contrapresión simulada.
      final frames = <Uint8List>[];
      var sent = 0, acked = 0, pauses = 0;
      var pos = r.start;
      final end = r.start + r.length;
      while (pos < end) {
        while (rangeShouldPause(sent, acked)) {
          pauses++;
          // Invitado confirma todo lo recibido (range-ack).
          acked = rangeAckedBytes(
              received: sent, startOffset: r.start, sentBytes: sent);
        }
        final n = (end - pos) > 64 * 1024 ? 64 * 1024 : end - pos;
        final payload = Uint8List.sublistView(data, pos, pos + n);
        expect(payload.length, lessThanOrEqualTo(64 * 1024));
        frames.add(buildRangeFrame(id, pos, payload));
        pos += n;
        sent += n;
      }
      expect(frames.length, 3); // 64K + 64K + 22K

      // Invitado web: reensambla por offset y verifica.
      final out = Uint8List(r.length);
      for (final f in frames) {
        final bd = ByteData.view(f.buffer);
        expect(bd.getUint32(0, Endian.big), id);
        final off = bd.getUint64(4, Endian.big);
        out.setRange(off - r.start, off - r.start + (f.length - 12),
            f.sublist(12));
      }
      expect(out, Uint8List.sublistView(data, r.start, end));
    });

    test('sin acks, el anfitrión se pausa tras 4 MB', () {
      var sent = 0;
      const acked = 0;
      while (!rangeShouldPause(sent, acked)) {
        sent += 64 * 1024;
      }
      // Se detiene justo al pasar de 4 MB sin confirmar.
      expect(sent, greaterThan(4 * 1024 * 1024));
      expect(sent, lessThanOrEqualTo(4 * 1024 * 1024 + 64 * 1024));
    });
  });
}
