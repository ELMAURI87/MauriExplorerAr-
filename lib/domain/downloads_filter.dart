import 'models.dart';

/// Filtro «Ocultar carpetas» de Descargas (v2.0.25).
/// Funciones puras para poder probarlas sin pantalla: la vista de
/// Descargas (y sus subcarpetas) puede ocultar las carpetas y
/// mostrar solo archivos; al desactivarlo todo vuelve a verse.
/// Las carpetas nunca se borran ni se mueven: solo se filtran.

String _norm(String p) {
  var s = p.trim().replaceAll('\\', '/');
  while (s.contains('//')) {
    s = s.replaceAll('//', '/');
  }
  if (s.length > 1 && s.endsWith('/')) s = s.substring(0, s.length - 1);
  return s;
}

/// ¿[path] es la carpeta Descargas (Download) de alguna unidad o
/// está dentro de ella? [volumeRoots] son las raíces de las unidades
/// (p. ej. /storage/emulated/0 y las SD/USB montadas).
bool isDownloadsPath(String path, List<String> volumeRoots) {
  final p = _norm(path);
  for (final root in volumeRoots) {
    final dl = '${_norm(root)}/Download';
    if (p == dl || p.startsWith('$dl/')) return true;
  }
  return false;
}

/// Elementos visibles con el filtro aplicado: con [hideFolders]
/// activo solo quedan los archivos; desactivado, la lista tal cual.
List<FileItem> visibleWithHideFolders(List<FileItem> items, bool hideFolders) =>
    hideFolders ? items.where((e) => !e.isDir).toList() : items;

/// Cuántas carpetas quedan ocultas con el filtro activo (0 si está
/// desactivado): para el aviso «N carpetas ocultas».
int hiddenFolderCount(List<FileItem> items, bool hideFolders) =>
    hideFolders ? items.where((e) => e.isDir).length : 0;
