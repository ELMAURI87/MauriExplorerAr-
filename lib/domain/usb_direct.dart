/// USB directa (v2.0.31): lógica pura de particiones y firmas de
/// sistema de archivos, sin Flutter, para poder probarla.
///
/// Mauricio probó la v2.0.30 y su USB Kingston se detecta por el
/// puerto C pero Android no la monta («android no pudo
/// montarla»). No quiere otro aviso: quiere abrir la USB. Cambio
/// de arquitectura: MauriExplorerAr lee la unidad directamente
/// con la USB Host API (BOT/SCSI en nativo), sin depender de que
/// Android la monte y sin formatear.
///
/// Esta lógica Dart espeja la detección nativa (UsbDirect.kt):
/// parseo MBR/GPT, firma del sistema de archivos y compuerta de
/// escritura. Lo que no se puede escribir de verdad (NTFS) se
/// se dice expresamente, nunca se finge escritura.
library;

import 'dart:typed_data';

/// Sistema de archivos detectado en una partición.
enum UsbFsKind { fat, exfat, ntfs, ext, apfs, bitlocker, unknown }

extension UsbFsKindInfo on UsbFsKind {
  String get label => switch (this) {
        UsbFsKind.fat => 'FAT32',
        UsbFsKind.exfat => 'exFAT',
        UsbFsKind.ntfs => 'NTFS',
        UsbFsKind.ext => 'ext2/3/4 (Linux)',
        UsbFsKind.apfs => 'APFS (Apple)',
        UsbFsKind.bitlocker => 'BitLocker (cifrada)',
        UsbFsKind.unknown => 'Formato no reconocido',
      };

  /// ¿MauriExplorerAr puede abrirlo directamente?
  bool get supported =>
      this == UsbFsKind.fat || this == UsbFsKind.exfat || this == UsbFsKind.ntfs;

  /// Escritura real en los tres formatos que Mauricio tiene
  /// (FAT32, exFAT y NTFS): la app los abre directamente y
  /// permite copiar hacia la USB, crear carpeta, renombrar y
  /// borrar en los tres, sin formatear.
  bool get writable => supported;

  String get accessLabel => !supported
      ? 'No se puede abrir directamente'
      : writable
          ? 'Lectura y escritura'
          : 'Solo lectura';
}

/// Una partición de la USB (MBR, GPT o unidad sin tabla).
class UsbPartition {
  final int index;
  final int startSector;
  final int sectorCount;
  final int sectorSize;
  final String typeLabel;
  final UsbFsKind fs;

  const UsbPartition({
    required this.index,
    required this.startSector,
    required this.sectorCount,
    this.sectorSize = 512,
    this.typeLabel = '',
    this.fs = UsbFsKind.unknown,
  });

  int get sizeBytes => sectorCount * sectorSize;
  bool get supported => fs.supported;
  bool get writable => fs.writable;

  UsbPartition copyWith({UsbFsKind? fs, int? index}) => UsbPartition(
        index: index ?? this.index,
        startSector: startSector,
        sectorCount: sectorCount,
        sectorSize: sectorSize,
        typeLabel: typeLabel,
        fs: fs ?? this.fs,
      );

  factory UsbPartition.fromMap(Map<String, dynamic> m) => UsbPartition(
        index: (m['index'] as num?)?.toInt() ?? 0,
        startSector: (m['startSector'] as num?)?.toInt() ?? 0,
        sectorCount: (m['sectorCount'] as num?)?.toInt() ?? 0,
        sectorSize: (m['sectorSize'] as num?)?.toInt() ?? 512,
        typeLabel: m['typeLabel'] as String? ?? '',
        fs: usbFsKindFromName(m['fs'] as String? ?? 'unknown'),
      );
}

UsbFsKind usbFsKindFromName(String name) => switch (name.toLowerCase()) {
      'fat' || 'fat32' || 'fat16' || 'fat12' => UsbFsKind.fat,
      'exfat' => UsbFsKind.exfat,
      'ntfs' => UsbFsKind.ntfs,
      'ext' || 'ext4' || 'ext3' || 'ext2' => UsbFsKind.ext,
      'apfs' => UsbFsKind.apfs,
      'bitlocker' => UsbFsKind.bitlocker,
      _ => UsbFsKind.unknown,
    };

int _u16(Uint8List b, int o) =>
    o + 2 <= b.length ? b[o] | (b[o + 1] << 8) : 0;
int _u32(Uint8List b, int o) => o + 4 <= b.length
    ? b[o] | (b[o + 1] << 8) | (b[o + 2] << 16) | (b[o + 3] << 24)
    : 0;
int _u64(Uint8List b, int o) =>
    o + 8 <= b.length ? _u32(b, o) | (_u32(b, o + 4) << 32) : 0;

String _ascii(Uint8List b, int o, int n) {
  if (o + n > b.length) return '';
  return String.fromCharCodes(b.sublist(o, o + n));
}

/// Detecta el sistema de archivos por la firma del sector de
/// arranque de la partición. [boot] son los primeros sectores
/// (al menos 3 para ver la magia ext en el desplazamiento 1080).
UsbFsKind detectFsSignature(Uint8List boot) {
  if (boot.length < 512) return UsbFsKind.unknown;
  final oem = _ascii(boot, 3, 8);
  if (oem == 'EXFAT   ') return UsbFsKind.exfat;
  if (oem == 'NTFS    ') return UsbFsKind.ntfs;
  if (oem == '-FVE-FS-') return UsbFsKind.bitlocker;
  if (_ascii(boot, 32, 4) == 'NXSB') return UsbFsKind.apfs;
  // FAT: bytes por sector válido y firma 0x55AA; etiqueta
  // FAT12/16 en 54 o FAT32 en 82 (algunos formateadores la dejan
  // en blanco, por eso también vale el BPB coherente).
  final bps = _u16(boot, 11);
  final spc = boot.length > 13 ? boot[13] : 0;
  final sig = boot.length >= 512 && boot[510] == 0x55 && boot[511] == 0xAA;
  final fatLabel = _ascii(boot, 82, 8).startsWith('FAT32') ||
      _ascii(boot, 54, 8).startsWith('FAT');
  if (sig &&
      (bps == 512 || bps == 1024 || bps == 2048 || bps == 4096) &&
      spc != 0 &&
      (spc & (spc - 1)) == 0 &&
      (fatLabel || _u16(boot, 14) != 0)) {
    return UsbFsKind.fat;
  }
  // ext2/3/4: magia 0xEF53 en el superbloque (1024 + 56).
  if (boot.length >= 1082 && _u16(boot, 1080) == 0xEF53) {
    return UsbFsKind.ext;
  }
  return UsbFsKind.unknown;
}

/// ¿El sector 0 es una tabla MBR protectora de GPT?
bool isProtectiveMbr(Uint8List sector0) {
  if (sector0.length < 512 || sector0[510] != 0x55 || sector0[511] != 0xAA) {
    return false;
  }
  for (var i = 0; i < 4; i++) {
    if (sector0[446 + i * 16 + 4] == 0xEE) return true;
  }
  return false;
}

/// Parsea la tabla MBR del sector 0. Devuelve particiones con
/// tipo y tamaño; lista vacía si no hay firma 0x55AA o no hay
/// entradas (unidad sin tabla: el llamador prueba superfloppy).
List<UsbPartition> parseMbr(Uint8List sector0, {int sectorSize = 512}) {
  final out = <UsbPartition>[];
  if (sector0.length < 512 || sector0[510] != 0x55 || sector0[511] != 0xAA) {
    return out;
  }
  for (var i = 0; i < 4; i++) {
    final o = 446 + i * 16;
    final type = sector0[o + 4];
    final start = _u32(sector0, o + 8);
    final count = _u32(sector0, o + 12);
    if (type == 0 || count == 0) continue;
    out.add(UsbPartition(
      index: out.length,
      startSector: start,
      sectorCount: count,
      sectorSize: sectorSize,
      typeLabel: 'MBR 0x${type.toRadixString(16).padLeft(2, '0')}',
    ));
  }
  return out;
}

/// Parsea la cabecera GPT (sector 1) y sus entradas.
/// [header] es el sector 1; [entries] el bloque de entradas
/// (normalmente 32 sectores de 512). Devuelve lista vacía si la
/// firma «EFI PART» no está.
List<UsbPartition> parseGpt(Uint8List header, Uint8List entries,
    {int sectorSize = 512}) {
  final out = <UsbPartition>[];
  if (_ascii(header, 0, 8) != 'EFI PART') return out;
  final entryCount = _u32(header, 80);
  final entrySize = _u32(header, 84);
  if (entrySize < 128 || entryCount == 0 || entryCount > 1024) return out;
  for (var i = 0; i < entryCount; i++) {
    final o = i * entrySize;
    if (o + 56 > entries.length) break;
    final typeGuid = entries.sublist(o, o + 16);
    if (typeGuid.every((b) => b == 0)) continue;
    final first = _u64(entries, o + 32);
    final last = _u64(entries, o + 40);
    if (last < first) continue;
    // Nombre UTF-16LE en +56 (36 caracteres).
    final nameUnits = <int>[];
    for (var j = 0; j < 36 && o + 56 + j * 2 + 2 <= entries.length; j++) {
      final u = _u16(entries, o + 56 + j * 2);
      if (u == 0) break;
      nameUnits.add(u);
    }
    final name = String.fromCharCodes(nameUnits).trim();
    out.add(UsbPartition(
      index: out.length,
      startSector: first,
      sectorCount: last - first + 1,
      sectorSize: sectorSize,
      typeLabel: name.isEmpty ? 'GPT' : 'GPT · $name',
    ));
  }
  return out;
}

/// Ruta marcador de la USB abierta directamente, para que
/// aparezca como destino en Mover/Copiar/Guardar sin fingir que
/// es una carpeta del teléfono: `usb://<ruta dentro de la USB>`.
const String kUsbDirectPrefix = 'usb://';

bool isUsbDirectPath(String path) => path.startsWith(kUsbDirectPrefix);

/// Ruta dentro de la USB («/Carpeta/archivo») desde el marcador.
String usbInnerPath(String path) {
  if (!isUsbDirectPath(path)) return path;
  final inner = path.substring(kUsbDirectPrefix.length);
  return inner.isEmpty ? '/' : (inner.startsWith('/') ? inner : '/$inner');
}

String usbDirectPath(String inner) =>
    '$kUsbDirectPrefix${inner.startsWith('/') ? inner : '/$inner'}';

/// Transición conectar/desconectar de la tarjeta USB directa:
/// al desconectar no queda capacidad ni nombre viejos (síntoma
/// que Mauricio ya reportó con la tarjeta montada).
class UsbDirectState {
  final bool open;
  final String deviceName;
  final UsbFsKind fs;
  final int totalBytes;
  final int freeBytes;

  const UsbDirectState({
    this.open = false,
    this.deviceName = '',
    this.fs = UsbFsKind.unknown,
    this.totalBytes = 0,
    this.freeBytes = 0,
  });

  static const closed = UsbDirectState();

  bool get writable => open && fs.writable;
  String get rootLabel =>
      open ? 'USB directa · $deviceName' : 'USB directa';

  UsbDirectState onDetached() => closed;
}
