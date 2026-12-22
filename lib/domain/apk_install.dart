/// Instalación de APK (v2.0.30): lógica pura de elección del
/// instalador, sin Flutter, para poder probarla.
///
/// Fallo de Mauricio (2026-12-22): al abrir la instalación de un
/// APK y repetirlo, también desde una tercera app eligiendo
/// MauriExplorerAr, la pantalla se quedaba blanca. Causa: desde
/// v2.0.28 el manifiesto registra VIEW para
/// application/vnd.android.package-archive (para abrir APK desde
/// otras apps en el visor) y «Instalar» lanzaba un ACTION_VIEW
/// genérico sin excluir a la propia MauriExplorerAr. Si la app
/// quedaba como predeterminada para APK, instalar se resolvía de
/// vuelta a MauriExplorerAr (bucle de apertura entrante) en vez de
/// al instalador del sistema, y al repetir la superficie quedaba
/// blanca. La instalación debe ir al instalador del sistema
/// excluyendo siempre el paquete propio.

/// Paquete de la propia app: jamás debe ser el instalador.
const ownPackage = 'com.mauridev.mauriexplorer';

/// Instaladores conocidos del sistema/OEM, en orden de
/// preferencia. Si ninguno aparece entre los candidatos, se usa
/// el selector del sistema excluyendo la propia app.
const knownInstallerPackages = [
  'com.google.android.packageinstaller',
  'com.android.packageinstaller',
  'com.miui.packageinstaller',
  'com.samsung.android.packageinstaller',
  'com.huawei.appmarket',
  'com.coloros.packageinstaller',
  'com.oppo.packageinstaller',
  'com.vivo.packageinstaller',
  'com.oneplus.packageinstaller',
];

/// Qué hacer con los candidatos que resuelven el intent de
/// instalación.
enum InstallerDecision {
  /// Lanzar directamente el paquete elegido.
  direct,

  /// Varios candidatos sin instalador claro: selector del
  /// sistema excluyendo MauriExplorerAr.
  chooserExcludingOwn,

  /// Solo la propia app (o nadie) resuelve: error legible en
  /// español, nunca bucle ni pantalla blanca.
  noInstaller,
}

class InstallerChoice {
  final InstallerDecision decision;
  final String? packageName;
  const InstallerChoice(this.decision, [this.packageName]);
}

/// Decide el instalador a partir de los paquetes candidatos que
/// resuelven ACTION_VIEW de un APK. La propia app se excluye
/// siempre, aunque sea la predeterminada.
InstallerChoice chooseInstaller(
  Iterable<String> candidatePackages, {
  String own = ownPackage,
}) {
  final candidates = <String>[];
  for (final p in candidatePackages) {
    final pkg = p.trim();
    if (pkg.isEmpty || pkg == own) continue;
    if (!candidates.contains(pkg)) candidates.add(pkg);
  }
  if (candidates.isEmpty) {
    return const InstallerChoice(InstallerDecision.noInstaller);
  }
  for (final known in knownInstallerPackages) {
    if (candidates.contains(known)) {
      return InstallerChoice(InstallerDecision.direct, known);
    }
  }
  if (candidates.length == 1) {
    return InstallerChoice(InstallerDecision.direct, candidates.single);
  }
  return const InstallerChoice(InstallerDecision.chooserExcludingOwn);
}

/// Resultado de intentar instalar, tal como lo devuelve el lado
/// nativo. [code]: launched, needsPermission, noInstaller,
/// missing o error. El mensaje ya viene en español; la UI nunca
/// muestra una excepción cruda ni se queda en blanco.
class InstallResult {
  final bool ok;
  final String code;
  final String message;
  const InstallResult({
    required this.ok,
    required this.code,
    required this.message,
  });

  factory InstallResult.fromMap(Map<String, dynamic>? m) {
    if (m == null) {
      return const InstallResult(
        ok: false,
        code: 'error',
        message: 'No se pudo iniciar la instalación. Inténtalo de nuevo.',
      );
    }
    return InstallResult(
      ok: m['ok'] as bool? ?? false,
      code: m['code'] as String? ?? 'error',
      message: m['message'] as String? ??
          'No se pudo iniciar la instalación. Inténtalo de nuevo.',
    );
  }

  bool get needsPermission => code == 'needsPermission';
}

/// Puerta de secuencia para aperturas entrantes: cada secuencia
/// se atiende una sola vez, aunque el aviso del canal y la
/// recogida al reanudar lleguen a la vez o se repita la apertura
/// con la actividad destruida. Sin esto, repetir la apertura de
/// un APK apilaba visores o dejaba la superficie en blanco.
class IncomingSeqGate {
  int _lastAccepted = 0;

  int get lastAccepted => _lastAccepted;

  /// True solo la primera vez que se ve [seq] (y para secuencias
  /// crecientes). Secuencias viejas o repetidas se descartan.
  bool accept(int seq) {
    if (seq <= _lastAccepted) return false;
    _lastAccepted = seq;
    return true;
  }
}
