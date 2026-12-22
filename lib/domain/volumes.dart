/// Volúmenes y USB OTG (v2.0.30): lógica pura de fusión y
/// clasificación, sin Flutter, para poder probarla.
///
/// Fallo de Mauricio (2026-12-22, regresión del de 2026-12-13):
/// con una USB en el puerto C, LOCAL decía «Sin unidad externa».
/// Causas: el lado nativo saltaba volúmenes sin `directory` y el
/// escaneo de /storage solo corría si no había ningún volumen
/// (con el interno presente, una USB montada en /storage/XXXX-XXXX
/// que StorageManager no expone con ruta nunca se añadía); Dart
/// filtraba `!primary && mounted`, así que una USB detectada pero
/// no montada/no compatible (NTFS, checking, unsupported…)
/// desaparecía y la UI afirmaba que no había ninguna; y no había
/// detección por el puerto (UsbManager) ni refresco al reanudar.
///
/// Enfoque nuevo: se fusionan SIEMPRE las tres fuentes —
/// StorageManager (con ruta derivada del uuid si falta directory),
/// escaneo de /storage y dispositivos USB del puerto — sin
/// duplicados, y la UI distingue sin USB / USB montada / USB
/// detectada pero no montada. Nunca se dice «no se detectó» si el
/// puerto ve un dispositivo o StorageManager ve un volumen sin
/// montar.

/// Volumen de almacenamiento detectado (interno, SD, USB OTG).
class VolumeInfo {
  final String path;
  final String name;
  final bool removable;
  final bool primary;
  final String state;
  final int totalBytes;
  final int availableBytes;

  /// UUID del volumen (p. ej. «1234-ABCD» en una USB FAT/exFAT).
  /// Permite derivar la ruta /storage/<uuid> cuando Android no
  /// expone `directory` y reconocer el mismo volumen en el
  /// escaneo de /storage.
  final String? uuid;

  /// Origen del dato: storageManager, storageScan o merged.
  final String source;

  const VolumeInfo({
    required this.path,
    required this.name,
    required this.removable,
    required this.primary,
    required this.state,
    this.totalBytes = 0,
    this.availableBytes = 0,
    this.uuid,
    this.source = 'storageManager',
  });

  factory VolumeInfo.fromMap(Map<String, dynamic> m) => VolumeInfo(
        path: m['path'] as String? ?? '',
        name: m['name'] as String? ?? '',
        removable: m['removable'] as bool? ?? false,
        primary: m['primary'] as bool? ?? false,
        state: m['state'] as String? ?? '',
        totalBytes: (m['totalBytes'] as num?)?.toInt() ?? 0,
        availableBytes: (m['availableBytes'] as num?)?.toInt() ?? 0,
        uuid: (m['uuid'] as String?)?.trim().isEmpty == true
            ? null
            : m['uuid'] as String?,
        source: m['source'] as String? ?? 'storageManager',
      );

  Map<String, dynamic> toMap() => {
        'path': path,
        'name': name,
        'removable': removable,
        'primary': primary,
        'state': state,
        'totalBytes': totalBytes,
        'availableBytes': availableBytes,
        'uuid': uuid,
        'source': source,
      };

  bool get mounted => state == 'mounted' || state == 'mounted_ro';

  /// Unidad externa visible en LOCAL: todo lo no primario que sea
  /// extraíble o venga del escaneo de /storage, montado o no.
  /// Antes se exigía `mounted` y una USB no compatible desaparecía.
  bool get isExternal =>
      !primary && (removable || source == 'storageScan' || source == 'merged');

  /// Identidad estable para fusionar y para la tarjeta en la UI.
  String get id {
    final u = uuid?.trim();
    if (u != null && u.isNotEmpty) return 'uuid:$u';
    if (path.isNotEmpty) return 'path:$path';
    return 'name:$name:$state';
  }

  /// Etiqueta visible: nombre del volumen si lo hay; si no, USB/SD.
  String get label {
    if (primary) return 'Interno';
    final n = name.trim();
    final last = path.isEmpty ? '' : path.split('/').last;
    if (n.isNotEmpty && n != last && n != uuid) return n;
    return 'USB / SD';
  }

  /// Estado en español para la tarjeta cuando no está montada.
  String get stateLabelEs => switch (state) {
        'mounted' => 'Montada',
        'mounted_ro' => 'Montada (solo lectura)',
        'checking' => 'Android la está comprobando',
        'unmounted' => 'Detectada, Android no la montó',
        'unsupported' => 'Formato no compatible con Android',
        'unmountable' => 'Android no pudo montarla',
        'removed' || 'bad_removal' || 'nofs' =>
          'Detectada, Android no la montó',
        _ => 'Detectada, Android no la montó',
      };

  VolumeInfo copyWith({
    String? path,
    String? name,
    bool? removable,
    bool? primary,
    String? state,
    int? totalBytes,
    int? availableBytes,
    String? uuid,
    String? source,
  }) =>
      VolumeInfo(
        path: path ?? this.path,
        name: name ?? this.name,
        removable: removable ?? this.removable,
        primary: primary ?? this.primary,
        state: state ?? this.state,
        totalBytes: totalBytes ?? this.totalBytes,
        availableBytes: availableBytes ?? this.availableBytes,
        uuid: uuid ?? this.uuid,
        source: source ?? this.source,
      );
}

/// Dispositivo USB visto en el puerto (UsbManager), monte o no
/// su almacenamiento. Es la prueba de que hay algo conectado al
/// puerto C aunque Android no monte la unidad.
class UsbDeviceInfo {
  final String id;
  final String name;
  final int vendorId;
  final int productId;
  final bool isStorage;

  const UsbDeviceInfo({
    required this.id,
    required this.name,
    this.vendorId = 0,
    this.productId = 0,
    this.isStorage = false,
  });

  factory UsbDeviceInfo.fromMap(Map<String, dynamic> m) => UsbDeviceInfo(
        id: m['id'] as String? ?? '',
        name: m['name'] as String? ?? 'Dispositivo USB',
        vendorId: (m['vendorId'] as num?)?.toInt() ?? 0,
        productId: (m['productId'] as num?)?.toInt() ?? 0,
        isStorage: m['isStorage'] as bool? ?? false,
      );

  String get label {
    final n = name.trim();
    return n.isEmpty ? 'USB' : n;
  }
}

/// Foto completa del almacenamiento: volúmenes fusionados más
/// dispositivos USB del puerto.
class StorageSnapshot {
  final List<VolumeInfo> volumes;
  final List<UsbDeviceInfo> usbDevices;

  const StorageSnapshot({
    this.volumes = const [],
    this.usbDevices = const [],
  });

  factory StorageSnapshot.fromMap(Map<String, dynamic> m) {
    final vols = ((m['volumes'] as List?) ?? [])
        .map((e) => VolumeInfo.fromMap(Map<String, dynamic>.from(e as Map)))
        .toList();
    final usb = ((m['usbDevices'] as List?) ?? [])
        .map((e) => UsbDeviceInfo.fromMap(Map<String, dynamic>.from(e as Map)))
        .toList();
    return StorageSnapshot(volumes: vols, usbDevices: usb);
  }

  /// Unidades externas (SD/USB), montadas o no. Una tarjeta por
  /// unidad en LOCAL, como confirmó Mauricio en v2.0.18, pero ya
  /// sin esconder las no montadas.
  List<VolumeInfo> get externalVolumes =>
      volumes.where((v) => v.isExternal).toList();

  List<VolumeInfo> get mountedExternals =>
      externalVolumes.where((v) => v.mounted).toList();

  List<UsbDeviceInfo> get usbStorageDevices =>
      usbDevices.where((d) => d.isStorage).toList();

  /// Dispositivos USB de almacenamiento que ninguna tarjeta de
  /// volumen explica todavía: hay algo en el puerto C pero
  /// Android no lo montó ni lo expone como volumen. Cada uno se
  /// muestra como «USB detectada, no montada», nunca como
  /// «sin unidad».
  ///
  /// Una SD montada no explica una USB del puerto (nombre tipo
  /// «Tarjeta SD»); una unidad externa montada sin nombre claro
  /// sí puede ser la propia USB ya montada.
  List<UsbDeviceInfo> get unexplainedUsbDevices {
    final usb = usbStorageDevices;
    if (usb.isEmpty) return const [];
    var explained = 0;
    for (final v in externalVolumes) {
      if (!v.mounted) {
        explained++; // volumen sin montar: ya tiene su tarjeta
      } else if (!_looksLikeSdCard(v)) {
        explained++; // probablemente la USB ya montada
      }
    }
    if (explained >= usb.length) return const [];
    return usb.sublist(explained);
  }

  bool get hasAnyExternal =>
      externalVolumes.isNotEmpty || unexplainedUsbDevices.isNotEmpty;
}

bool _looksLikeSdCard(VolumeInfo v) {
  final n = v.name.toLowerCase();
  return n.contains('sd') ||
      n.contains('tarjeta') ||
      n.contains('card') ||
      n.contains('micro');
}

String _normPath(String p) {
  var s = p.trim().replaceAll('\\', '/');
  while (s.contains('//')) {
    s = s.replaceAll('//', '/');
  }
  if (s.length > 1 && s.endsWith('/')) s = s.substring(0, s.length - 1);
  return s;
}

/// ¿Es [name] un directorio de montaje de /storage que puede ser
/// una unidad extraíble? Excluye el contenedor interno
/// (emulated/self) para no duplicar ni marcar externo el interno.
bool isStorageScanCandidate(String name) =>
    name.isNotEmpty && name != 'emulated' && name != 'self';

/// Fusiona los volúmenes de StorageManager con el escaneo de
/// /storage, siempre (antes el escaneo solo corría si la lista
/// estaba vacía y la USB se perdía tras el interno).
///
/// - Un volumen sin ruta pero con uuid gana /storage/<uuid>.
/// - El mismo volumen visto por las dos fuentes se fusiona por
///   ruta o por uuid (el directorio /storage/XXXX-XXXX lleva el
///   uuid como nombre), sin duplicados.
/// - El interno nunca se duplica ni se marca externo: el escaneo
///   no aporta emulated/self y una ruta primaria gana siempre.
List<VolumeInfo> mergeVolumes({
  required List<VolumeInfo> fromStorageManager,
  required List<VolumeInfo> fromStorageScan,
  String primaryPath = '/storage/emulated/0',
}) {
  final out = <VolumeInfo>[];

  int indexOfSame(VolumeInfo v) {
    for (var i = 0; i < out.length; i++) {
      final o = out[i];
      final sameUuid = v.uuid != null &&
          v.uuid!.isNotEmpty &&
          o.uuid != null &&
          o.uuid!.toLowerCase() == v.uuid!.toLowerCase();
      final samePath = v.path.isNotEmpty &&
          o.path.isNotEmpty &&
          _normPath(v.path) == _normPath(o.path);
      final scanMatchesUuid = v.path.isNotEmpty &&
          o.uuid != null &&
          _normPath(v.path) == '/storage/${o.uuid}';
      final uuidMatchesScan = v.uuid != null &&
          o.path.isNotEmpty &&
          _normPath(o.path) == '/storage/${v.uuid}';
      if (sameUuid || samePath || scanMatchesUuid || uuidMatchesScan) {
        return i;
      }
    }
    return -1;
  }

  VolumeInfo withDerivedPath(VolumeInfo v) {
    if (v.path.isEmpty && v.uuid != null && v.uuid!.isNotEmpty) {
      return v.copyWith(path: '/storage/${v.uuid}');
    }
    return v;
  }

  void add(VolumeInfo raw) {
    var v = withDerivedPath(raw);
    // El interno manda: si la ruta es la primaria, es primario y
    // no extraíble, venga de la fuente que venga.
    if (_normPath(v.path) == _normPath(primaryPath)) {
      v = v.copyWith(primary: true, removable: false);
    }
    final i = indexOfSame(v);
    if (i < 0) {
      out.add(v);
      return;
    }
    final o = out[i];
    final primary = o.primary || v.primary;
    out[i] = VolumeInfo(
      path: o.path.isNotEmpty ? o.path : v.path,
      // Nombre real de StorageManager antes que el del directorio.
      name: (o.source == 'storageManager' && o.name.trim().isNotEmpty)
          ? o.name
          : (v.name.trim().isNotEmpty ? v.name : o.name),
      removable: primary ? false : (o.removable || v.removable),
      primary: primary,
      // El estado de StorageManager es el fiable; el del escaneo
      // solo rellena si aquel no dice nada útil.
      state: o.state.isNotEmpty && o.state != 'unknown' ? o.state : v.state,
      totalBytes: o.totalBytes > 0 ? o.totalBytes : v.totalBytes,
      availableBytes:
          o.availableBytes > 0 ? o.availableBytes : v.availableBytes,
      uuid: o.uuid ?? v.uuid,
      source: o.source == v.source ? o.source : 'merged',
    );
  }

  for (final v in fromStorageManager) {
    add(v);
  }
  for (final v in fromStorageScan) {
    final name = v.path.split('/').last;
    if (!isStorageScanCandidate(name)) continue;
    // Un directorio de escaneo que es el interno no es externo.
    if (_normPath(v.path) == _normPath(primaryPath)) continue;
    add(v.copyWith(
      removable: true,
      primary: false,
      uuid: v.uuid ?? (name.contains('-') ? name : null),
      source: 'storageScan',
    ));
  }

  // Interno primero, después externas montadas y por último las
  // detectadas sin montar (visibles, pero tras las utilizables).
  out.sort((a, b) {
    if (a.primary != b.primary) return a.primary ? -1 : 1;
    if (a.mounted != b.mounted) return a.mounted ? -1 : 1;
    return a.label.toLowerCase().compareTo(b.label.toLowerCase());
  });
  return out;
}


/// Raíces navegables desde una foto: interno + externas
/// montadas + Descargas. Una unidad desconectada o sin montar
/// nunca queda como raíz muerta en selectores Mover/Copiar/
/// Guardar, y conectar otra USB sustituye nombre/capacidad sin
/// reutilizar la foto anterior.
List<(String, String)> mountedRoots(
  StorageSnapshot snap, {
  String primaryRoot = '/storage/emulated/0',
}) {
  final out = <(String, String)>[(primaryRoot, 'Interno')];
  final seen = {primaryRoot};
  for (final v in snap.mountedExternals) {
    if (v.path.isNotEmpty && seen.add(v.path)) {
      out.add((v.path, v.label));
    }
  }
  out.add(('$primaryRoot/Download', 'Descargas'));
  return out;
}
