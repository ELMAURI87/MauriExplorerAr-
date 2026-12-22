import 'package:flutter/material.dart';

import '../data/services.dart';
import 'theme.dart';

/// Flujo de instalación de APK (v2.0.30), compartido por el
/// visor APK y los menús Instalar de explorador y búsqueda.
///
/// Antes «Instalar» lanzaba un ACTION_VIEW genérico que podía
/// resolverse de vuelta a MauriExplorerAr (registrada para APK
/// desde v2.0.28) y al repetir la apertura la pantalla quedaba
/// blanca. Ahora el lado nativo va al instalador del sistema
/// excluyendo la propia app y devuelve un resultado legible:
/// aquí se enseña siempre — permiso de orígenes desconocidos con
/// ida a ajustes y vuelta visible, sin instalador o error —,
/// nunca blanco silencioso.
Future<void> installApkFlow(BuildContext context, String path) async {
  final result = await Native.installApk(path);
  if (!context.mounted) return;
  if (result.ok) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(result.message)),
    );
    return;
  }
  if (result.needsPermission) {
    final open = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        icon: const OrbIcon3D(
            icon: Icons.install_mobile, color: kGold, size: 56),
        title: const Text('Permiso para instalar'),
        content: Text(result.message),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c, false),
            child: const Text('Ahora no'),
          ),
          FilledButton.icon(
            icon: const Icon(Icons.settings),
            label: const Text('Abrir ajustes'),
            autofocus: true,
            onPressed: () => Navigator.pop(c, true),
          ),
        ],
      ),
    );
    if (open == true && context.mounted) {
      final launched = await Native.openInstallPermissionSettings();
      if (!launched && context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text(
              'No se pudieron abrir los ajustes. Ve a Ajustes > Aplicaciones > MauriExplorerAr > Instalar aplicaciones desconocidas.'),
        ));
      }
    }
    return;
  }
  await showDialog<void>(
    context: context,
    builder: (c) => AlertDialog(
      icon: const OrbIcon3D(
          icon: Icons.error_outline, color: kRed, size: 56),
      title: const Text('No se pudo instalar'),
      content: Text(result.message),
      actions: [
        FilledButton(
          autofocus: true,
          onPressed: () => Navigator.pop(c),
          child: const Text('Volver'),
        ),
      ],
    ),
  );
}
