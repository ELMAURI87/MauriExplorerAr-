import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:mauriexplorer/domain/usb_direct.dart';

Uint8List sector([void Function(Uint8List b)? fill]) {
  final b = Uint8List(512);
  fill?.call(b);
  return b;
}

void putAscii(Uint8List b, int o, String s) {
  for (var i = 0; i < s.length; i++) {
    b[o + i] = s.codeUnitAt(i);
  }
}

void putU32(Uint8List b, int o, int v) {
  b[o] = v & 0xFF;
  b[o + 1] = (v >> 8) & 0xFF;
  b[o + 2] = (v >> 16) & 0xFF;
  b[o + 3] = (v >> 24) & 0xFF;
}

void putU64(Uint8List b, int o, int v) {
  putU32(b, o, v & 0xFFFFFFFF);
  putU32(b, o + 4, (v >> 32) & 0xFFFFFFFF);
}

void main() {
  group('firmas de sistema de archivos', () {
    test('NTFS se detecta y es escribible', () {
      final boot = sector((b) {
        putAscii(b, 3, 'NTFS    ');
        b[510] = 0x55;
        b[511] = 0xAA;
      });
      final fs = detectFsSignature(boot);
      expect(fs, UsbFsKind.ntfs);
      expect(fs.supported, isTrue);
      expect(fs.writable, isTrue);
      expect(fs.accessLabel, 'Lectura y escritura');
    });

    test('exFAT se detecta y es escribible', () {
      final boot = sector((b) => putAscii(b, 3, 'EXFAT   '));
      final fs = detectFsSignature(boot);
      expect(fs, UsbFsKind.exfat);
      expect(fs.writable, isTrue);
    });

    test('FAT32 con etiqueta y BPB coherente es escribible', () {
      final boot = sector((b) {
        b[11] = 0x00;
        b[12] = 0x02; // 512 bytes/sector
        b[13] = 64; // sectores/clúster
        b[14] = 32; // reservados
        putAscii(b, 82, 'FAT32   ');
        b[510] = 0x55;
        b[511] = 0xAA;
      });
      expect(detectFsSignature(boot), UsbFsKind.fat);
      expect(UsbFsKind.fat.writable, isTrue);
    });

    test('ext4 y APFS se reconocen pero no se abren', () {
      final ext = Uint8List(2048);
      ext[1080] = 0x53;
      ext[1081] = 0xEF;
      expect(detectFsSignature(ext), UsbFsKind.ext);
      expect(UsbFsKind.ext.supported, isFalse);

      final apfs = sector((b) => putAscii(b, 32, 'NXSB'));
      expect(detectFsSignature(apfs), UsbFsKind.apfs);
      expect(UsbFsKind.apfs.supported, isFalse);
    });

    test('BitLocker se reconoce como cifrada', () {
      final boot = sector((b) => putAscii(b, 3, '-FVE-FS-'));
      expect(detectFsSignature(boot), UsbFsKind.bitlocker);
      expect(UsbFsKind.bitlocker.supported, isFalse);
    });

    test('sector vacío es desconocido', () {
      expect(detectFsSignature(sector()), UsbFsKind.unknown);
      expect(detectFsSignature(Uint8List(100)), UsbFsKind.unknown);
    });
  });

  group('particiones MBR', () {
    test('una partición NTFS típica de Kingston', () {
      final mbr = sector((b) {
        final o = 446;
        b[o] = 0x80; // activa
        b[o + 4] = 0x07; // NTFS/exFAT
        putU32(b, o + 8, 2048);
        putU32(b, o + 12, 62521344);
        b[510] = 0x55;
        b[511] = 0xAA;
      });
      final parts = parseMbr(mbr);
      expect(parts, hasLength(1));
      expect(parts.single.startSector, 2048);
      expect(parts.single.sectorCount, 62521344);
      expect(parts.single.sizeBytes, 62521344 * 512);
      expect(isProtectiveMbr(mbr), isFalse);
    });

    test('MBR protectora GPT se reconoce', () {
      final mbr = sector((b) {
        b[446 + 4] = 0xEE;
        putU32(b, 446 + 8, 1);
        putU32(b, 446 + 12, 0xFFFFFFFF);
        b[510] = 0x55;
        b[511] = 0xAA;
      });
      expect(isProtectiveMbr(mbr), isTrue);
    });

    test('sin firma no hay particiones', () {
      expect(parseMbr(sector()), isEmpty);
    });
  });

  group('particiones GPT', () {
    test('dos particiones con nombre', () {
      final header = sector((b) {
        putAscii(b, 0, 'EFI PART');
        putU32(b, 80, 128); // entradas
        putU32(b, 84, 128); // tamaño de entrada
      });
      final entries = Uint8List(128 * 128);
      void entry(int i, int first, int last, String name) {
        final o = i * 128;
        entries[o] = 0xA2; // GUID de tipo no nulo
        putU64(entries, o + 32, first);
        putU64(entries, o + 40, last);
        for (var j = 0; j < name.length; j++) {
          entries[o + 56 + j * 2] = name.codeUnitAt(j);
        }
      }

      entry(0, 2048, 1050623, 'EFI');
      entry(1, 1050624, 62521343, 'Datos');
      final parts = parseGpt(header, entries);
      expect(parts, hasLength(2));
      expect(parts[0].typeLabel, contains('EFI'));
      expect(parts[1].startSector, 1050624);
      expect(parts[1].sectorCount, 62521343 - 1050624 + 1);
    });

    test('cabecera sin firma no da particiones', () {
      expect(parseGpt(sector(), Uint8List(16384)), isEmpty);
    });
  });

  group('ruta marcador y estado', () {
    test('usb:// ida y vuelta', () {
      expect(isUsbDirectPath('usb:///Fotos'), isTrue);
      expect(isUsbDirectPath('/storage/emulated/0'), isFalse);
      expect(usbInnerPath('usb:///Fotos/a.jpg'), '/Fotos/a.jpg');
      expect(usbInnerPath('usb://'), '/');
      expect(usbDirectPath('/Fotos'), 'usb:///Fotos');
      expect(usbDirectPath('Fotos'), 'usb:///Fotos');
    });

    test('al desconectar no queda capacidad vieja', () {
      const open = UsbDirectState(
        open: true,
        deviceName: 'Kingston',
        fs: UsbFsKind.ntfs,
        totalBytes: 32000000000,
        freeBytes: 10000000000,
      );
      final after = open.onDetached();
      expect(after.open, isFalse);
      expect(after.totalBytes, 0);
      expect(after.freeBytes, 0);
      expect(after.deviceName, isEmpty);
      expect(after.writable, isFalse);
    });

    test('compuerta de escritura por formato', () {
      expect(UsbFsKind.fat.writable, isTrue);
      expect(UsbFsKind.exfat.writable, isTrue);
      expect(UsbFsKind.ntfs.writable, isTrue);
      expect(UsbFsKind.unknown.writable, isFalse);
    });
  });
}
