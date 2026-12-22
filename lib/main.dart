import 'dart:async';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'data/services.dart';
import 'data/whatsapp_watch.dart';
import 'data/incoming_open.dart';
import 'domain/models.dart';
import 'ui/theme.dart';
import 'ui/explorer.dart';
import 'ui/network.dart';
import 'ui/search.dart';
import 'ui/browser.dart';
import 'ui/duplicates.dart';
import 'ui/whatsapp_watch.dart';
import 'ui/incoming_open.dart';
import 'data/usb_direct.dart';
import 'ui/usb_direct.dart';

// MauriExplorerAr · Home "explorador oscuro eléctrico"
// By Mauricio Flores
void main() {
  WidgetsFlutterBinding.ensureInitialized();
  // Nunca superficie blanca/grís silenciosa dentro de
  // MauriExplorerAr (aclaración de Mauricio 2026-12-22: la
  // pantalla blanca es en la app, no en el instalador): si un
  // widget falla al construirse se enseña un error visible sobre
  // el fondo oscuro, con salida atrás.
  ErrorWidget.builder = (details) => const Material(
        color: kBg,
        child: Center(
          child: Padding(
            padding: EdgeInsets.all(24),
            child: Text(
              'Algo falló al mostrar esta pantalla. Pulsa atrás para volver; si se repite, cierra y abre MauriExplorerAr.',
              textAlign: TextAlign.center,
              style: TextStyle(color: Colors.white, fontSize: 16),
            ),
          ),
        ),
      );
  // Fluidez: caché de miniaturas amplia para no regenerar al hacer scroll.
  PaintingBinding.instance.imageCache.maximumSize = 400;
  PaintingBinding.instance.imageCache.maximumSizeBytes = 96 << 20;
  runApp(const ProviderScope(child: MauriApp()));
  // v2.0.19: si el servidor explorable quedó encendido, vuelve solo
  // (también cuando el proceso resucita sin pantalla tras un corte
  // del sistema o un reinicio del teléfono).
  LocalNode.instance.restoreExplore();
  // v2.0.26: la vigilancia de descargas de WhatsApp también vuelve
  // sola si quedó encendida.
  WhatsAppWatch.instance.restore();
  // v2.0.28: apertura de archivos desde otras apps (p. ej. un PDF
  // de WhatsApp elegido en «Abrir con»): se registra el canal y
  // se recoge cualquier petición ya guardada en nativo.
  IncomingOpen.instance.register();
}

class MauriApp extends StatefulWidget {
  const MauriApp({super.key});
  @override
  State<MauriApp> createState() => _MauriAppState();
}

/// Manejador global de la apertura desde la notificación de
/// WhatsApp (v2.0.27): vive sobre el Navigator, no en una
/// pantalla concreta, así el diálogo de guardar aparece con la
/// app cerrada, en segundo plano o abierta en cualquier pantalla.
/// Al volver a primer plano se recoge la petición guardada en
/// nativo (pull), por si el aviso del canal se perdió.
class _MauriAppState extends State<MauriApp> with WidgetsBindingObserver {
  final _navKey = GlobalKey<NavigatorState>();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    WhatsAppWatch.instance.openRequest.addListener(_onWaOpen);
    IncomingOpen.instance.request.addListener(_onIncoming);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    WhatsAppWatch.instance.openRequest.removeListener(_onWaOpen);
    IncomingOpen.instance.request.removeListener(_onIncoming);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      WhatsAppWatch.instance.pullOpenRequest();
      IncomingOpen.instance.pull();
      // Vuelta del instalador/ajustes u otra app: redibujar y
      // atender cualquier apertura que quedara esperando al
      // Navigator (nunca superficie blanca, v2.0.30).
      _onIncoming();
      if (mounted) setState(() {});
      WidgetsBinding.instance.scheduleFrame();
    }
  }

  /// Apertura desde otra app (v2.0.28): el PDF (o imagen, vídeo…)
  /// se abre en su visor con «Guardar en…», con la app cerrada,
  /// en segundo plano o abierta en cualquier pantalla.
  int _handlingIncomingSeq = 0;

  void _onIncoming() {
    final req = IncomingOpen.instance.request.value;
    if (req == null || req.seq == _handlingIncomingSeq) return;
    _handlingIncomingSeq = req.seq;
    // Navegación tras frame programado (con la app en reposo un
    // postFrame sin frame no corre) y consumo solo cuando el
    // Navigator ya atendió la petición: si aún no está listo
    // (frío, actividad recreada), la petición no se pierde y se
    // reintenta al reanudar. Una sola vez por secuencia.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final ctx = _navKey.currentContext;
      if (ctx == null) {
        _handlingIncomingSeq = 0;
        return;
      }
      if (handleIncomingRequest(ctx, req)) {
        IncomingOpen.instance.consume();
      } else {
        _handlingIncomingSeq = 0;
      }
    });
    WidgetsBinding.instance.scheduleFrame();
  }

  void _onWaOpen() {
    final req = WhatsAppWatch.instance.openRequest.value;
    if (req == null) return;
    // Si la sección ya está abierta, ella misma atiende la
    // petición con su diálogo (sin apilar otra pantalla).
    if (WhatsAppWatchScreen.isOpen) return;
    WhatsAppWatch.instance.consumeOpenRequest();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _navKey.currentState?.push(MaterialPageRoute(
          builder: (_) => WhatsAppWatchScreen(
              autoHandle: true, autoHandlePath: req.path)));
    });
    WidgetsBinding.instance.scheduleFrame();
  }

  @override
  Widget build(BuildContext context) => MaterialApp(
        title: 'MauriExplorerAr',
        theme: mauriTheme(),
        debugShowCheckedModeBanner: false,
        navigatorKey: _navKey,
        // Fondo oscuro bajo cualquier ruta/transición: al volver
        // del instalador/ajustes o repetir una apertura nunca se
        // ve la ventana en blanco mientras Flutter redibuja.
        builder: (context, child) =>
            ColoredBox(color: kBg, child: child ?? const SizedBox.expand()),
        home: const HomeScreen(),
      );
}

const _root = '/storage/emulated/0';
const _trashPath = '$_root/.MauriExplorerAr/Papelera';
const _native = MethodChannel('mauriexplorer/native');

class _Category {
  final String title;
  final String subtitle;
  final IconData icon;
  final Color color;
  final String path;
  final Set<String>? onlyExts;
  /// Categoría de BIBLIOTECA vía MediaStore (images/video/audio/documents/
  /// apk/compressed/recent). Null = carpeta normal de LOCAL/RED.
  final String? kind;
  /// Identidad de tarjeta SD/USB (vol:… / usb:… / none) para
  /// actuar sobre la unidad exacta aunque no tenga ruta montada.
  final String? id;
  const _Category(this.title, this.subtitle, this.icon, this.color, this.path,
      [this.onlyExts, this.id])
      : kind = null;
  const _Category.lib(this.title, this.subtitle, this.icon, this.color, this.kind)
      : path = _root,
        onlyExts = null,
        id = null;
}

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});
  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen>
    with WidgetsBindingObserver {
  int _tab = 0; // 0 LOCAL · 1 BIBLIOTECA · 2 RED
  bool _granted = true;
  StorageSnapshot _snapshot = const StorageSnapshot();
  StreamSubscription<StorageSnapshot>? _volSub;
  Timer? _volTimer;
  int _total = 0, _available = 0; // bytes reales vía StatFs (nativo)

  /// Unidades externas montadas o no (v2.0.30): antes se filtraba
  /// solo montadas y una USB no compatible desaparecía diciendo
  /// «sin unidad» estando conectada al puerto C.
  List<VolumeInfo> get _externalVolumes => _snapshot.externalVolumes;
  List<UsbDeviceInfo> get _unexplainedUsb =>
      _snapshot.unexplainedUsbDevices;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _init();
    // USB/SD en vivo: conectar o quitar una memoria con la app
    // abierta refresca Local sin reiniciar, incluida la USB
    // detectada en el puerto aunque Android no la monte.
    _volSub = Native.volumeEvents.listen((snap) {
      if (mounted) setState(() => _snapshot = snap);
    }, onError: (_) {});
    // Red de seguridad del ciclo conectar → desconectar →
    // conectar otra (síntoma de Mauricio: la tarjeta conservaba
    // la capacidad de la USB anterior): si el teléfono se come
    // un evento de desconexión/montaje, la foto se renueva sola
    // cada pocos segundos y la capacidad vieja desaparece o se
    // sustituye por la de la nueva USB sin reiniciar la app.
    _volTimer = Timer.periodic(const Duration(seconds: 3), (_) {
      if (mounted) _refreshVolumes();
    });
    // La apertura desde la notificación de WhatsApp la atiende el
    // manejador global de MauriApp (v2.0.27), no esta pantalla.
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _volSub?.cancel();
    _volTimer?.cancel();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Al volver a primer plano (p. ej. tras conectar la USB con
    // la app en segundo plano o volver del selector SAF) se
    // refresca el almacenamiento: antes no había refresco al
    // reanudar y la tarjeta seguía diciendo «sin unidad».
    if (state == AppLifecycleState.resumed) _refreshVolumes();
  }

  Future<StorageSnapshot> _refreshVolumes() async {
    final snap = await Native.storageSnapshot();
    if (mounted) setState(() => _snapshot = snap);
    return snap;
  }

  /// Pull-to-refresh de LOCAL (pedido de Mauricio 2026-12-22:
  /// arrastrar hacia abajo refresca sin ir al botón actualizar).
  /// Recarga volúmenes SD/USB y capacidades — limpia la capacidad
  /// vieja al desconectar y lee la nueva al conectar otra —,
  /// almacenamiento interno, permiso/Recibidos y estado/contador
  /// de «Vigilar descargas de WhatsApp» (abajo del todo). En TV
  /// sigue existiendo el botón de refrescar de la cabecera para
  /// el mando.
  Future<void> _pullRefresh() async {
    await initPrimaryRoot();
    try {
      _granted = await Native.hasAllFiles();
    } catch (_) {}
    await _refreshVolumes();
    await _loadStorage();
    await WhatsAppWatch.instance.refreshNow();
    if (mounted) setState(() {});
  }

  Future<void> _init() async {
    await initPrimaryRoot();
    await Favorites.ensureLoaded();
    try {
      _granted = await Native.hasAllFiles();
      _snapshot = await Native.storageSnapshot();
      // v2.0.28: los archivos que llegan desde otras apps los
      // atiende el manejador global de MauriApp (visor con
      // «Guardar en…» o aviso de recibidos), ya no esta pantalla.
    } catch (_) {}
    await _loadStorage();
    if (mounted) setState(() {});
  }

  Future<void> _openVolume(VolumeInfo v) async {
    // Refrescar al tocar: la unidad pudo montarse (o quitarse)
    // desde la última foto.
    final snap = await _refreshVolumes();
    if (!mounted) return;
    final current = snap.externalVolumes
        .where((e) => e.id == v.id)
        .firstOrNull;
    final vol = current ?? v;
    if (!vol.mounted) {
      // v2.0.31: Mauricio quiere abrir la USB, no otro aviso.
      // Si ya está abierta directamente, ir a su explorador.
      if (UsbDirect.state.value.open) {
        await Navigator.push(context, MaterialPageRoute(
            builder: (_) => UsbDirectScreen(title: vol.label)));
        return;
      }
      await _showUnmountedHelp(
        title: vol.label,
        detail:
            'La unidad está detectada, pero Android no la montó (${vol.stateLabelEs.toLowerCase()}). '
            'MauriExplorerAr puede leerla directamente ella misma '
            '(FAT32, exFAT y NTFS, con lectura y escritura) sin '
            'formatearla.',
        pathForSaf: vol.path,
        deviceId: snap.usbStorageDevices.firstOrNull?.id,
      );
      return;
    }
    if (vol.path.isNotEmpty && await volumeReadable(vol.path)) {
      if (!mounted) return;
      _open(_Category(vol.label, 'Unidad externa', Icons.usb, kTeal, vol.path));
      return;
    }
    // Montada pero sin acceso directo: concesión SAF del sistema
    // (queda guardada) y vuelta visible a esta tarjeta.
    final launched = await Native.requestVolumeAccess(vol.path);
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(launched
            ? 'Concede el acceso a «${vol.label}» en el selector del sistema y vuelve a tocar la tarjeta.'
            : 'No se pudo abrir el selector de acceso para «${vol.label}».')));
  }

  Future<void> _openUsbDevice(UsbDeviceInfo d) async {
    final snap = await _refreshVolumes();
    if (!mounted) return;
    // Si al refrescar ya montó, su tarjeta de volumen manda.
    if (snap.unexplainedUsbDevices.isEmpty && snap.mountedExternals.isNotEmpty) {
      await _openVolume(snap.mountedExternals.first);
      return;
    }
    if (UsbDirect.state.value.open) {
      await Navigator.push(context, MaterialPageRoute(
          builder: (_) => UsbDirectScreen(title: d.label)));
      return;
    }
    await _showUnmountedHelp(
      title: d.label,
      detail:
          'Hay un dispositivo USB de almacenamiento conectado al puerto C, pero Android no montó su unidad. '
          'MauriExplorerAr puede leerla directamente ella misma '
          '(FAT32, exFAT y NTFS, con lectura y escritura) sin '
          'formatearla.',
      pathForSaf: '',
      deviceId: d.id,
    );
  }

  /// Diálogo (nunca hoja inferior) para una USB detectada pero
  /// no montada: explicación en español y salidas reales —
  /// selector SAF del sistema, revisar formato y probar en
  /// Archivos de Android — en vez de negar que esté conectada.
  Future<void> _showUnmountedHelp({
    required String title,
    required String detail,
    required String pathForSaf,
    String? deviceId,
  }) async {
    final action = await showDialog<String>(
      context: context,
      builder: (c) => AlertDialog(
        icon: const OrbIcon3D(icon: Icons.usb_off, color: kGold, size: 56),
        title: Text('$title: detectada, no montada'),
        content: Text(
            '$detail\n\nPulsa «Abrir USB directamente» y acepta el '
            'permiso del sistema: verás sus carpetas y archivos y '
            'podrás copiar en ambos sentidos, crear carpetas, '
            'renombrar y borrar. El selector SAF queda como vía '
            'secundaria. Formatear no hace falta y borraría todo.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c, 'close'),
            child: const Text('Cerrar'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(c, 'refresh'),
            child: const Text('Actualizar'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(c, 'saf'),
            child: const Text('Abrir selector SAF'),
          ),
          FilledButton.icon(
            icon: const Icon(Icons.usb),
            label: const Text('Abrir USB directamente'),
            autofocus: true,
            onPressed: () => Navigator.pop(c, 'direct'),
          ),
        ],
      ),
    );
    if (!mounted) return;
    if (action == 'direct') {
      await openUsbDirectly(context, deviceId: deviceId, title: title);
      if (mounted) _refreshVolumes();
    } else if (action == 'refresh') {
      final snap = await _refreshVolumes();
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text(snap.mountedExternals.isNotEmpty
              ? 'La unidad ya está montada: toca su tarjeta para abrirla.'
              : 'Sigue detectada sin montar. Prueba el selector SAF, mira si Archivos de Android la ve y qué formato muestra el PC; no formatees sin copia.')));
    } else if (action == 'saf') {
      final launched = await Native.requestVolumeAccess(pathForSaf);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text(launched
              ? 'Elige la USB en el selector del sistema y concede el acceso; al volver, la tarjeta se actualizará.'
              : 'No se pudo abrir el selector del sistema. Prueba en Archivos de Android.')));
    }
  }

  Future<void> _loadStorage() async {
    try {
      final info = await _native.invokeMapMethod<String, dynamic>(
          'storageInfo', {'path': _root});
      _total = (info?['totalBytes'] as num?)?.toInt() ?? 0;
      _available = (info?['availableBytes'] as num?)?.toInt() ?? 0;
    } catch (_) {
      _total = 0;
      _available = 0;
    }
  }

  int get _used => (_total - _available).clamp(0, _total);
  double get _fraction => _total > 0 ? _used / _total : 0;

  void _open(_Category cat) {
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) =>
            ExplorerScreen(
                title: cat.title,
                path: cat.path,
                onlyExts: cat.onlyExts,
                libraryKind: cat.kind),
      ),
    );
  }

  Future<void> _openTrash() async {
    await Directory(kTrashDir).create(recursive: true);
    if (!mounted) return;
    _open(_Category(
        'Papelera', 'Archivos eliminados', Icons.delete, kRed, kTrashDir));
  }

  // ── LIMPIAR: menú con la limpieza de siempre y el buscador de duplicados.
  Future<void> _cleanMenu() async {
    final v = await showDialog<String>(
      context: context,
      builder: (c) => AlertDialog(
        icon: const OrbIcon3D(icon: Icons.cleaning_services, color: kCyan, size: 56),
        title: const Text('LIMPIAR'),
        content: Column(mainAxisSize: MainAxisSize.min, children: [
          ListTile(
            leading: const Icon(Icons.cleaning_services, color: kCyan),
            title: const Text('Limpiar papelera y caché'),
            subtitle: const Text('Vacía la papelera y la caché de la app'),
            onTap: () => Navigator.pop(c, 'clean'),
          ),
          ListTile(
            leading: const Icon(Icons.content_copy, color: kGold),
            title: const Text('Buscar duplicados'),
            subtitle: const Text(
                'Encuentra archivos repetidos en todo el almacenamiento y libera espacio'),
            onTap: () => Navigator.pop(c, 'dup'),
          ),
        ]),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(c), child: const Text('Cancelar')),
        ],
      ),
    );
    if (!mounted) return;
    if (v == 'clean') {
      _clean();
    } else if (v == 'dup') {
      Navigator.push(
          context, MaterialPageRoute(builder: (_) => const DuplicatesScreen()));
    }
  }

  // ── LIMPIAR: vacía papelera + caché propia, con confirmación y tamaño real.
  Future<int> _dirSize(Directory d) async {
    var total = 0;
    try {
      await for (final e in d.list(recursive: true, followLinks: false)) {
        if (e is File) {
          try {
            total += await e.length();
          } catch (_) {}
        }
      }
    } catch (_) {}
    return total;
  }

  List<Directory> get _cleanTargets => [
        Directory(_trashPath),
        Directory('$_root/.MauriExplorerAr/cache'),
        Directory('$_root/Android/data/com.mauridev.mauriexplorer/cache'),
      ];

  Future<void> _clean() async {
    var size = 0;
    for (final d in _cleanTargets) {
      size += await _dirSize(d);
    }
    if (!mounted) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        icon: const OrbIcon3D(icon: Icons.cleaning_services, color: kCyan, size: 56),
        title: const Text('Limpiar'),
        content: Text(size > 0
            ? 'Se vaciarán la papelera y la caché de MauriExplorerAr.\n\n'
                'Se liberarán ${fmtSize(size)}. Esta acción no se puede deshacer.'
            : 'La papelera y la caché ya están vacías. No hay nada que limpiar.'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(c, false), child: const Text('Cancelar')),
          if (size > 0)
            FilledButton(
                onPressed: () => Navigator.pop(c, true), child: const Text('LIMPIAR')),
        ],
      ),
    );
    if (ok != true) return;
    var freed = 0;
    for (final d in _cleanTargets) {
      freed += await _dirSize(d);
      try {
        await for (final e in d.list(followLinks: false)) {
          await e.delete(recursive: true);
        }
      } catch (_) {}
    }
    await _loadStorage();
    if (!mounted) return;
    setState(() {});
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('Limpieza completada: ${fmtSize(freed)} liberados ⚡')),
    );
  }

  // ── Atrás en inicio: preguntar antes de salir (pedido de Mauricio:
  // deslizar atrás no debe cerrar la app de una vez).
  Future<void> _confirmExit() async {
    final exit = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        icon: const OrbIcon3D(icon: Icons.exit_to_app, color: kCyan, size: 56),
        title: const Text('Salir de MauriExplorerAr'),
        content: const Text('¿Deseas salir de la aplicación?'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(c, false),
              child: const Text('Cancelar')),
          FilledButton(
              onPressed: () => Navigator.pop(c, true),
              child: const Text('Salir')),
        ],
      ),
    );
    if (exit == true) await SystemNavigator.pop();
  }

  @override
  Widget build(BuildContext context) {
    final isTv = MediaQuery.sizeOf(context).width >= 900;
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        // En BIBLIOTECA o RED, atrás lleva a LOCAL en vez de salir
        // (pedido de Mauricio); en LOCAL pregunta si desea salir.
        if (_tab != 0) {
          setState(() => _tab = 0);
        } else {
          _confirmExit();
        }
      },
      child: Scaffold(
      body: ElectricBackground(
        child: SafeArea(
          child: RefreshIndicator(
            color: kCyan,
            backgroundColor: kCard,
            onRefresh: _pullRefresh,
            child: ListView(
            // Siempre desplazable: el gesto de arrastrar hacia
            // abajo funciona aunque la lista quepa en pantalla.
            physics: const AlwaysScrollableScrollPhysics(),
            padding: EdgeInsets.symmetric(horizontal: isTv ? 48 : 18, vertical: 16),
            children: [
              _header(),
              const SizedBox(height: 18),
              // Tarjeta de almacenamiento interno primero; debajo, la
              // tarjeta LOCAL / BIBLIOTECA / RED (pedido de Mauricio).
              _storageCard(),
              const SizedBox(height: 18),
              _tabs(),
              if (!_granted) ...[
                const SizedBox(height: 16),
                ElectricCard(
                  accent: kGold,
                  onTap: () async {
                    await Native.requestAllFiles();
                    _init();
                  },
                  child: const Row(
                    children: [
                      OrbIcon3D(icon: Icons.lock_open, color: kGold, size: 48),
                      SizedBox(width: 14),
                      Expanded(
                        child: Text(
                          'Permitir acceso a todos los archivos para explorar el dispositivo',
                          style: TextStyle(fontWeight: FontWeight.w700),
                        ),
                      ),
                      Icon(Icons.chevron_right, color: kGold),
                    ],
                  ),
                ),
              ],
              const SizedBox(height: 14),
              ElectricCard(
                accent: kGreen,
                onTap: () => _open(const _Category(
                    'Recibidos', 'Compartidos con MauriExplorerAr',
                    Icons.download, kGreen,
                    '$_root/Download/MauriExplorerAr/Recibidos')),
                child: const Row(children: [
                  OrbIcon3D(icon: Icons.download, color: kGreen, size: 44),
                  SizedBox(width: 12),
                  Expanded(child: Text(
                      'Recibidos: archivos compartidos con MauriExplorerAr',
                      style: TextStyle(fontWeight: FontWeight.w700))),
                  Icon(Icons.chevron_right, color: kGreen),
                ]),
              ),
              AnimatedSwitcher(
                duration: const Duration(milliseconds: 280),
                child: switch (_tab) {
                  0 => _localTab(isTv),
                  1 => _libraryTab(isTv),
                  _ => _networkTab(),
                },
              ),
              const SizedBox(height: 30),
              const Center(
                child: Text(
                  '⚡ By Mauricio Flores ⚡',
                  style: TextStyle(
                    color: kCyan,
                    fontWeight: FontWeight.w800,
                    letterSpacing: 1.6,
                    shadows: [Shadow(color: kCyan, blurRadius: 12)],
                  ),
                ),
              ),
              const SizedBox(height: 8),
            ],
            ),
          ),
        ),
      ),
      ),
    );
  }

  Widget _header() => Row(
        children: [
          const OrbIcon3D(icon: Icons.folder_open, color: kBlue, size: 58),
          const SizedBox(width: 14),
          const Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'MauriExplorerAr',
                  style: TextStyle(
                    fontSize: 27,
                    fontWeight: FontWeight.w900,
                    letterSpacing: .4,
                    shadows: [Shadow(color: kCyan, blurRadius: 16)],
                  ),
                ),
                Text(
                  'By Mauricio Flores',
                  style: TextStyle(color: kCyan, fontWeight: FontWeight.w700, letterSpacing: 1.2),
                ),
              ],
            ),
          ),
          ElectricTap(
            borderRadius: 16,
            onTap: () => Navigator.push(context,
                MaterialPageRoute(builder: (_) => const SearchScreen())),
            builder: (_, focused) => Container(
              decoration: card3d(focused: focused, radius: 16),
              padding: const EdgeInsets.all(11),
              child: const Icon(Icons.search, color: kCyan),
            ),
          ),
          const SizedBox(width: 8),
          ElectricTap(
            borderRadius: 16,
            onTap: () => Navigator.push(context,
                MaterialPageRoute(builder: (_) => const BrowserScreen())),
            builder: (_, focused) => Container(
              decoration: card3d(focused: focused, radius: 16),
              padding: const EdgeInsets.all(11),
              child: const Icon(Icons.public, color: kCyan),
            ),
          ),
          const SizedBox(width: 8),
          ElectricTap(
            borderRadius: 16,
            onTap: _init,
            builder: (_, focused) => Container(
              decoration: card3d(focused: focused, radius: 16),
              padding: const EdgeInsets.all(11),
              child: const Icon(Icons.refresh, color: kCyan),
            ),
          ),
        ],
      );

  Widget _tabs() {
    const labels = ['LOCAL', 'BIBLIOTECA', 'RED'];
    const icons = [Icons.phone_android, Icons.collections_bookmark, Icons.lan];
    return Container(
      decoration: card3d(radius: 18),
      padding: const EdgeInsets.all(5),
      child: Row(
        children: [
          for (var i = 0; i < labels.length; i++)
            Expanded(
              child: ElectricTap(
                borderRadius: 14,
                autofocus: i == 0,
                onTap: () => setState(() => _tab = i),
                builder: (_, focused) => AnimatedContainer(
                  duration: const Duration(milliseconds: 220),
                  padding: const EdgeInsets.symmetric(vertical: 11),
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(14),
                    gradient: _tab == i
                        ? const LinearGradient(colors: [kCyan, kBlue])
                        : null,
                    border: Border.all(
                      color: focused ? Colors.white : Colors.transparent,
                      width: focused ? 2 : 0,
                    ),
                    boxShadow: _tab == i
                        ? [BoxShadow(color: kCyan.withOpacity(.55), blurRadius: 16)]
                        : null,
                  ),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Icon(icons[i],
                          size: 18,
                          color: _tab == i ? const Color(0xFF00131C) : Colors.white70),
                      const SizedBox(width: 7),
                      Text(
                        labels[i],
                        style: TextStyle(
                          fontWeight: FontWeight.w900,
                          letterSpacing: 1.4,
                          fontSize: 13,
                          color: _tab == i ? const Color(0xFF00131C) : Colors.white70,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  // ── LOCAL ────────────────────────────────────────────────────────────────
  // Solo almacenamiento real (v2.0.1, pedido de Mauricio: «En local debes
  // quitar los accesos a biblioteca») más Recientes (v2.0.7, pedido
  // expreso: «Agrega también la tarjeta de reciente en local»), que abre
  // los últimos archivos reales vía MediaStore (kind 'recent'), igual
  // que en BIBLIOTECA. El resto de categorías vive solo en BIBLIOTECA.
  Widget _localTab(bool isTv) {
    final externals = _externalVolumes;
    final big = <_Category>[
      const _Category('Almacenamiento', 'Memoria interna', Icons.storage, kCyan, _root),
      const _Category(
          'Descargas', 'Carpeta Download', Icons.download, kBlue, '$_root/Download'),
      const _Category.lib(
          'Recientes', 'Últimos archivos', Icons.history, kViolet, 'recent'),
      const _Category('Favoritos', 'Marcados con estrella', Icons.star, kGold, _root),
      // Una tarjeta por unidad extraíble detectada (USB OTG y
      // SD), montada o no, con nombre y espacio o estado en
      // español; aparecen en vivo al conectarlas (v2.0.30).
      for (final v in externals)
        _Category(
            v.label,
            v.mounted
                ? (v.totalBytes > 0
                    ? '${fmtSize(v.availableBytes)} libres de ${fmtSize(v.totalBytes)}'
                    : 'Unidad externa')
                : v.stateLabelEs,
            v.mounted ? Icons.usb : Icons.usb_off,
            v.mounted ? kTeal : kGold,
            v.path,
            null,
            'vol:${v.id}'),
      // USB vista en el puerto C sin volumen que la explique:
      // tarjeta visible de detectada no montada, nunca «sin
      // unidad» habiendo algo conectado.
      for (final d in _unexplainedUsb)
        _Category(d.label, 'USB detectada, Android no la montó',
            Icons.usb_off, kGold, _root, null, 'usb:${d.id}'),
      if (externals.isEmpty && _unexplainedUsb.isEmpty)
        const _Category('SD / USB', 'Sin unidad externa', Icons.sd_card,
            kTeal, _root, null, 'none'),
      // Papelera se abre con _openTrash (crea la carpeta si no existe).
      const _Category('Papelera', 'Archivos eliminados', Icons.delete, kRed, _trashPath),
    ];
    return Column(
      key: const ValueKey('local'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SectionTitle('Explorar'),
        _grid(big, isTv, onTap: (cat) {
          if (cat.title == 'Papelera') { _openTrash(); return; }
          if (cat.title == 'Favoritos') {
            Navigator.push(context, MaterialPageRoute(
                builder: (_) => const ExplorerScreen(
                    title: 'Favoritos', path: _root, fixedPaths: [])));
            return;
          }
          final catId = cat.id ?? '';
          if (catId.startsWith('vol:')) {
            final vol = externals
                .where((v) => 'vol:${v.id}' == catId)
                .firstOrNull;
            if (vol != null) { _openVolume(vol); return; }
          }
          if (catId.startsWith('usb:')) {
            final dev = _unexplainedUsb
                .where((d) => 'usb:${d.id}' == catId)
                .firstOrNull;
            if (dev != null) { _openUsbDevice(dev); return; }
          }
          if (catId == 'none' || cat.title == 'SD / USB') {
            // Sin unidad en la foto actual: refrescar al tocar
            // por si acaba de conectarse, y solo afirmar que no
            // hay nada si el puerto y StorageManager tampoco ven
            // ninguna unidad.
            _refreshVolumes().then((snap) {
              if (!mounted) return;
              if (!snap.hasAnyExternal) {
                ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
                    content: Text('No se detectó ninguna SD ni USB conectado. '
                        'Conéctalo y aparecerá aquí al momento.')));
              }
            });
            return;
          }
          _open(cat);
        }),
        // v2.0.30 (pedido de Mauricio): «Vigilar descargas de
        // WhatsApp» va abajo del todo en LOCAL, después de la
        // cuadrícula de categorías; se llega haciendo scroll y el
        // foco D-pad la alcanza tras Papelera. Mantiene estado,
        // contador de pendientes y acceso a su pantalla.
        ValueListenableBuilder<int>(
          valueListenable: WhatsAppWatch.instance.tick,
          builder: (_, __, ___) {
            final wa = WhatsAppWatch.instance;
            return Padding(
              padding: const EdgeInsets.only(top: 14),
              child: ElectricCard(
                accent: kGreen,
                onTap: () => Navigator.push(
                    context,
                    MaterialPageRoute(
                        builder: (_) => const WhatsAppWatchScreen())),
                child: Row(children: [
                  const OrbIcon3D(icon: Icons.chat, color: kGreen, size: 52),
                  const SizedBox(width: 14),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text('Vigilar descargas de WhatsApp',
                            style: TextStyle(
                                fontSize: 16.5, fontWeight: FontWeight.w800)),
                        Text(
                          wa.pending.isNotEmpty
                              ? '${wa.pending.length} archivo(s) esperando dónde guardarlos'
                              : wa.on
                                  ? 'Encendido: te preguntaré dónde guardar cada descarga'
                                  : 'Pregúntame dónde guardar lo que descargues de WhatsApp',
                          style: TextStyle(
                              color: wa.pending.isNotEmpty
                                  ? kGold
                                  : Colors.white70,
                              fontWeight: wa.pending.isNotEmpty
                                  ? FontWeight.w700
                                  : FontWeight.normal),
                        ),
                      ],
                    ),
                  ),
                  Icon(wa.on ? Icons.visibility : Icons.visibility_off,
                      color: wa.on ? kGreen : Colors.white38),
                  const SizedBox(width: 6),
                  const Icon(Icons.chevron_right, color: Colors.white54),
                ]),
              ),
            );
          },
        ),
      ],
    );
  }

  Widget _storageCard() => ElectricCard(
        padding: const EdgeInsets.all(20),
        onTap: () => _open(const _Category(
            'Almacenamiento', 'Memoria interna', Icons.storage, kCyan, _root)),
        child: Row(
          children: [
            StorageRing(fraction: _fraction, size: 128),
            const SizedBox(width: 20),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text('Almacenamiento interno',
                      style: TextStyle(fontSize: 18, fontWeight: FontWeight.w800)),
                  const SizedBox(height: 8),
                  Text(
                    _total > 0
                        ? '${fmtSize(_used)} usados de ${fmtSize(_total)}'
                        : 'Calculando espacio…',
                    style: const TextStyle(color: Colors.white70),
                  ),
                  Text(
                    _total > 0 ? '${fmtSize(_available)} libres' : '',
                    style: const TextStyle(color: kGreen, fontWeight: FontWeight.w700),
                  ),
                  const SizedBox(height: 14),
                  // Botón LIMPIAR (descarga eléctrica propia; no abre la carpeta).
                  ElectricTap(
                    borderRadius: 14,
                    sparkColor: kGreen,
                    onTap: _cleanMenu,
                    builder: (_, focused) => Container(
                      padding:
                          const EdgeInsets.symmetric(horizontal: 22, vertical: 12),
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(14),
                        gradient: const LinearGradient(colors: [kCyan, kBlue]),
                        border: Border.all(
                          color: focused ? Colors.white : Colors.transparent,
                          width: focused ? 2.4 : 0,
                        ),
                        boxShadow: [
                          BoxShadow(color: kCyan.withOpacity(.6), blurRadius: 18)
                        ],
                      ),
                      child: const Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(Icons.cleaning_services,
                              color: Color(0xFF00131C), size: 19),
                          SizedBox(width: 8),
                          Text(
                            'LIMPIAR',
                            style: TextStyle(
                              color: Color(0xFF00131C),
                              fontWeight: FontWeight.w900,
                              letterSpacing: 1.6,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      );

  // ── BIBLIOTECA ───────────────────────────────────────────────────────────
  // Cada icono abre su categoría real vía MediaStore nativo (v2.0.1):
  // al pulsar debe verse contenido, con contador y fecha descendente.
  Widget _libraryTab(bool isTv) {
    final cats = <_Category>[
      const _Category.lib(
          'Imágenes', 'Fotos y capturas', Icons.image, kViolet, 'images'),
      const _Category.lib(
          'Vídeos', 'Películas y clips', Icons.play_circle_fill, kPink, 'video'),
      const _Category.lib(
          'Audio', 'Música y notas de voz', Icons.music_note, kGreen, 'audio'),
      const _Category.lib('Documentos', 'PDF, texto y oficina',
          Icons.description, kBlue, 'documents'),
      const _Category.lib('Aplicaciones', 'Archivos APK', Icons.android,
          Color(0xFF3DDC84), 'apk'),
      const _Category.lib('Comprimidos', 'ZIP, RAR, 7z…', Icons.inventory_2,
          kOrange, 'compressed'),
      const _Category.lib(
          'Recientes', 'Últimos archivos', Icons.history, kViolet, 'recent'),
      const _Category('Favoritos', 'Marcados con estrella', Icons.star, kGold, _root),
      const _Category(
          'Descargas', 'Carpeta Download', Icons.download, kBlue, '$_root/Download'),
    ];
    return Column(
      key: const ValueKey('biblioteca'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SectionTitle('Biblioteca multimedia'),
        _grid(cats, isTv, onTap: (cat) {
          if (cat.title == 'Favoritos') {
            Navigator.push(context, MaterialPageRoute(
                builder: (_) => const ExplorerScreen(
                    title: 'Favoritos', path: _root, fixedPaths: [])));
            return;
          }
          _open(cat);
        }),
      ],
    );
  }

  // ── RED ──────────────────────────────────────────────────────────────────
  // Todas las opciones directamente en la pestaña (v2.0.1): antes había
  // una sola tarjeta grande y Mauricio reportó que «allí no funciona nada».
  Widget _networkTab() => Column(
        key: const ValueKey('red'),
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const SectionTitle('Red'),
          NetworkOptions(onReceived: () async {
            await Directory('$_root/Download').create(recursive: true);
            if (!mounted) return;
            _open(const _Category('Recibidos', 'Archivos que llegan a Descargas',
                Icons.download, kBlue, '$_root/Download'));
          }),
        ],
      );

  Widget _grid(List<_Category> cats, bool isTv,
          {required void Function(_Category) onTap}) =>
      GridView.builder(
        shrinkWrap: true,
        physics: const NeverScrollableScrollPhysics(),
        gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
          crossAxisCount: isTv ? 4 : 2,
          mainAxisSpacing: 14,
          crossAxisSpacing: 14,
          childAspectRatio: isTv ? 1.35 : 1.12,
        ),
        itemCount: cats.length,
        itemBuilder: (_, i) {
          final cat = cats[i];
          return ElectricCard(
            accent: cat.color,
            padding: const EdgeInsets.all(16),
            onTap: () => onTap(cat),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                OrbIcon3D(icon: cat.icon, color: cat.color, size: isTv ? 72 : 62),
                const SizedBox(height: 12),
                Text(
                  cat.title,
                  textAlign: TextAlign.center,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                      fontWeight: FontWeight.w800, fontSize: isTv ? 18 : 16),
                ),
                const SizedBox(height: 3),
                Text(
                  cat.subtitle,
                  textAlign: TextAlign.center,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(color: Colors.white60, fontSize: 12.5),
                ),
              ],
            ),
          );
        },
      );
}
