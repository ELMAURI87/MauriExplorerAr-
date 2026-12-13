// MauriExplorerAr — Fase 4: Red / PasaArchivos.
// - Local (misma WiFi): descubrimiento UDP broadcast + servidor HTTP
//   local para enviar/recibir con QR y código, progreso, velocidad,
//   cancelación e historial.
// - Internet: sala PasaArchivos en el Worker de Cloudflare de Mauricio
//   (URL configurable en Store). El Worker solo hace la señalización;
//   el archivo va directo por WebRTC (flutter_webrtc) con el mismo
//   protocolo que la web/APK de PasaArchivos (file-meta/ready/ack…),
//   así que es compatible con ellos.
// - Servidor HTTP y FTP locales; clientes FTP y WebDAV con dart:io.
// - SFTP/SMB: pantalla de conexión honesta (sin motor incluido aún).
// Creado por Mauricio Flores.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/material.dart' hide KeepAlive;
import 'package:flutter/services.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:share_plus/share_plus.dart';

import '../data/keep_alive.dart';
import '../data/services.dart';
import '../domain/models.dart';
import 'archives.dart';
import 'theme.dart';

const int kDiscoveryPort = 48123;
const int kLocalHttpPort = 48124;
const int kFtpPort = 48125;
const String kDefaultWorkerUrl =
    'https://pasa-archivos.mauricio-pasaarchivos.workers.dev';

String _base(String p) =>
    p.split('/').where((e) => e.isNotEmpty).lastOrNull ?? p;

String _deviceName() {
  try {
    final h = Platform.localHostname.trim();
    if (h.isNotEmpty && h != 'localhost') return h;
  } catch (_) {}
  return 'MauriExplorerAr';
}

String _randomId() {
  final r = Random.secure();
  return List.generate(
      12, (_) => 'ABCDEFGHJKMNPQRSTUVWXYZ23456789'[r.nextInt(31)]).join();
}

/// Botones Copiar / Compartir para un enlace o código del servidor.
class CopyShareButtons extends StatelessWidget {
  final String copyText;
  final String shareText;
  final String copiedMessage;
  const CopyShareButtons({
    super.key,
    required this.copyText,
    required this.shareText,
    this.copiedMessage = 'Enlace copiado',
  });
  @override
  Widget build(BuildContext context) {
    return Row(children: [
      Expanded(child: OutlinedButton.icon(
        icon: const Icon(Icons.copy),
        label: const Text('Copiar'),
        onPressed: () async {
          await Clipboard.setData(ClipboardData(text: copyText));
          if (context.mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
                SnackBar(content: Text(copiedMessage)));
          }
        },
      )),
      const SizedBox(width: 10),
      Expanded(child: FilledButton.icon(
        icon: const Icon(Icons.share),
        label: const Text('Compartir'),
        onPressed: () async {
          try {
            await Share.share(shareText);
          } catch (_) {
            await Clipboard.setData(ClipboardData(text: shareText));
            if (context.mounted) {
              ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
                  content: Text('No se pudo compartir: texto copiado')));
            }
          }
        },
      )),
    ]);
  }
}

Future<String?> localIp() async {
  try {
    final ifs = await NetworkInterface.list(
        type: InternetAddressType.IPv4, includeLoopback: false);
    String? fallback;
    for (final ni in ifs) {
      for (final a in ni.addresses) {
        final ip = a.address;
        if (ip.startsWith('192.168.') ||
            ip.startsWith('10.') ||
            RegExp(r'^172\.(1[6-9]|2\d|3[01])\.').hasMatch(ip)) {
          return ip;
        }
        fallback ??= ip;
      }
    }
    return fallback;
  } catch (_) {
    return null;
  }
}

Future<String> _uniqueDest(String dir, String name) async {
  await Directory(dir).create(recursive: true);
  final dot = name.lastIndexOf('.');
  final stem = dot > 0 ? name.substring(0, dot) : name;
  final ext = dot > 0 ? name.substring(dot) : '';
  var i = 0;
  while (true) {
    final path = i == 0 ? '$dir/$name' : '$dir/$stem ($i)$ext';
    try {
      await File(path).create(exclusive: true);
      return path;
    } on FileSystemException {
      i++;
    }
  }
}

/// Expande carpetas a sus archivos (recursivo) para compartir/enviar.
Future<List<String>> expandToFiles(List<String> paths) async {
  final out = <String>[];
  for (final p in paths) {
    if (await FileSystemEntity.isDirectory(p)) {
      try {
        await for (final e
            in Directory(p).list(recursive: true, followLinks: false)) {
          if (e is File) out.add(e.path);
        }
      } catch (_) {}
    } else if (await File(p).exists()) {
      out.add(p);
    }
  }
  return out;
}

/// Compartir: diálogo Material sencillo (v2.0.12). La hoja inferior
/// eléctrica salía en blanco en el teléfono de Mauricio tras seleccionar
/// uno o varios, pese al parche de altura de v2.0.11; se cambia el
/// enfoque: showDialog con botones Material planos, sin ElectricMenuSheet
/// ni ElectricTap, para que las dos opciones se vean siempre.
Future<void> showShareSheet(BuildContext context, List<String> paths) async {
  if (paths.isEmpty) return;
  final choice = await showDialog<String>(
    context: context,
    builder: (c) => AlertDialog(
      title: const Text('Compartir'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text('${paths.length} elemento(s) seleccionado(s)'),
          const SizedBox(height: 16),
          FilledButton.icon(
            autofocus: true,
            icon: const Icon(Icons.send),
            label: const Text('PasaArchivos (dentro de la app)'),
            onPressed: () => Navigator.pop(c, 'pasa'),
          ),
          const SizedBox(height: 10),
          FilledButton.icon(
            icon: const Icon(Icons.share),
            label: const Text('Compartir de Android'),
            onPressed: () => Navigator.pop(c, 'android'),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(c),
          child: const Text('Cancelar'),
        ),
      ],
    ),
  );
  if (!context.mounted || choice == null) return;
  final files = await expandToFiles(paths);
  if (!context.mounted) return;
  if (files.isEmpty) {
    ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
        content: Text('No hay archivos que compartir (carpeta vacía)')));
    return;
  }
  if (choice == 'pasa') {
    await Navigator.push(context,
        MaterialPageRoute(builder: (_) => PasaShareScreen(paths: files)));
  } else {
    try {
      await Share.shareXFiles(files.map((p) => XFile(p)).toList());
    } catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('No se pudo compartir: $e')));
      }
    }
  }
}

/// Elegir cómo enviar con PasaArchivos: local o internet.
class PasaShareScreen extends StatelessWidget {
  final List<String> paths;
  const PasaShareScreen({super.key, required this.paths});
  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Enviar con PasaArchivos')),
      body: ListView(padding: const EdgeInsets.all(16), children: [
        Text('${paths.length} archivo(s):',
            style: const TextStyle(fontWeight: FontWeight.bold)),
        for (final p in paths.take(8))
          Text('· ${_base(p)}', style: const TextStyle(color: Colors.white70)),
        if (paths.length > 8) Text('· y ${paths.length - 8} más…'),
        const SizedBox(height: 20),
        _bigOption(
            context,
            Icons.wifi,
            kCyan,
            'Red local (misma WiFi)',
            'Descubre dispositivos cercanos y envía directo',
            () => LocalPasaScreen(sendPaths: paths)),
        const SizedBox(height: 12),
        _bigOption(
            context,
            Icons.public,
            kGold,
            'Internet (sala con código)',
            'Crea una sala y comparte el código o el QR',
            () => InternetPasaScreen(sendPaths: paths)),
      ]),
    );
  }
}

Widget _bigOption(BuildContext context, IconData icon, Color color,
    String title, String subtitle, Widget Function() open) {
  return FocusCard(
    onTap: () =>
        Navigator.push(context, MaterialPageRoute(builder: (_) => open())),
    child: Row(children: [
      Icon(icon, color: color, size: 44),
      const SizedBox(width: 14),
      Expanded(
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(title,
              style:
                  const TextStyle(fontSize: 17, fontWeight: FontWeight.bold)),
          Text(subtitle, style: const TextStyle(color: Colors.white70)),
        ]),
      ),
      const Icon(Icons.chevron_right, color: Colors.white54),
    ]),
  );
}

/// Opciones de RED, visibles directamente en la pestaña RED de la home
/// (v2.0.1: antes había una sola tarjeta grande y Mauricio reportó que
/// «allí no funciona nada»). Cada opción abre su pantalla al tocar/D-pad.
class NetworkOptions extends StatelessWidget {
  /// Acción de «Recibidos» (la home abre Descargas); si es null, no se muestra.
  final VoidCallback? onReceived;
  const NetworkOptions({super.key, this.onReceived});
  @override
  Widget build(BuildContext context) {
    final options = <(IconData, Color, String, String, Widget Function())>[
      (
        Icons.wifi,
        kCyan,
        'PasaArchivos · Red local',
        'Enviar y recibir en la misma WiFi, con QR y código',
        () => const LocalPasaScreen()
      ),
      (
        Icons.public,
        kGold,
        'PasaArchivos · Internet',
        'Sala con código vía tu Cloudflare, directo por WebRTC',
        () => const InternetPasaScreen()
      ),
      (
        Icons.dns,
        kGreen,
        'Servidores locales (HTTP / FTP)',
        'Este dispositivo sirve archivos a la red local',
        () => const LocalServersScreen()
      ),
      (
        Icons.travel_explore,
        kFolder,
        'Servidor para explorar',
        'Otros dispositivos exploran las carpetas que tú permitas',
        () => const ExploreServerScreen()
      ),
      (
        Icons.folder_shared,
        kCyan,
        'Cliente FTP',
        'Conectar a un servidor FTP y explorar/descargar/subir',
        () => const FtpClientScreen()
      ),
      (
        Icons.cloud,
        kGold,
        'Cliente WebDAV',
        'Nextcloud, ownCloud y servidores WebDAV',
        () => const WebDavClientScreen()
      ),
      (
        Icons.lock,
        Colors.white70,
        'SFTP / SMB',
        'Estado honesto y alternativas que sí funcionan',
        () => const SftpSmbScreen()
      ),
    ];
    final node = LocalNode.instance;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ValueListenableBuilder<int>(
          valueListenable: node.tick,
          builder: (_, __, ___) => node.running
              ? Padding(
                  padding: const EdgeInsets.only(bottom: 12),
                  child: Container(
                    decoration: card3d(accent: kGreen),
                    padding: const EdgeInsets.all(12),
                    child: Row(children: [
                      const Icon(Icons.sensors, color: kGreen),
                      const SizedBox(width: 10),
                      Expanded(
                          child: Text(
                              'Servidor local encendido en ${node.address}'
                              '${node.exploreEnabled ? ' · explorable' : ''}'
                              '${node.uploadEnabled ? ' · recepción' : ''}',
                              style: const TextStyle(
                                  fontWeight: FontWeight.w700))),
                    ]),
                  ),
                )
              : const SizedBox.shrink(),
        ),
        for (final o in options) ...[
          _bigOption(context, o.$1, o.$2, o.$3, o.$4, o.$5),
          const SizedBox(height: 12),
        ],
        if (onReceived != null)
          FocusCard(
            onTap: onReceived,
            child: const Row(children: [
              Icon(Icons.download, color: kBlue, size: 44),
              SizedBox(width: 14),
              Expanded(
                child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('Recibidos',
                          style: TextStyle(
                              fontSize: 17, fontWeight: FontWeight.bold)),
                      Text('Archivos que llegan a Descargas',
                          style: TextStyle(color: Colors.white70)),
                    ]),
              ),
              Icon(Icons.chevron_right, color: Colors.white54),
            ]),
          ),
      ],
    );
  }
}

/// Pantalla principal de Red (fase 4).
class NetworkScreen extends StatelessWidget {
  const NetworkScreen({super.key});
  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Red')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: const [
          NetworkOptions(),
          SizedBox(height: 12),
          Text('Creado por Mauricio Flores',
              textAlign: TextAlign.center,
              style: TextStyle(color: kGold, fontWeight: FontWeight.w600)),
        ],
      ),
    );
  }
}

/// Una transferencia en curso o terminada (local o internet).
class Transfer {
  final String name;
  final int total;
  final bool sending;
  final String peer;
  int done = 0;
  bool finished = false;
  bool ok = false;
  bool cancelled = false;
  String? error;
  final DateTime started = DateTime.now();
  void Function()? onCancel;
  Transfer(this.name, this.total, {required this.sending, required this.peer});
  double get fraction => total <= 0 ? 0 : (done / total).clamp(0, 1);
  double get speedBps {
    final s = DateTime.now().difference(started).inMilliseconds / 1000;
    return s <= 0 ? 0 : done / s;
  }

  String get statusText {
    if (cancelled) return 'Cancelado';
    if (error != null) return 'Error: $error';
    if (finished) return ok ? 'Completado' : 'Interrumpido';
    return '${fmtSize(done)} de ${fmtSize(total)} · '
        '${fmtSize(speedBps.round())}/s';
  }
}

class _Peer {
  final String id;
  String name;
  String ip;
  int port;
  DateTime lastSeen;
  _Peer(this.id, this.name, this.ip, this.port, this.lastSeen);
}

/// Nodo local compartido: servidor HTTP + descubrimiento UDP.
/// Vive como singleton para seguir recibiendo al navegar.
class LocalNode {
  static final LocalNode instance = LocalNode._();
  LocalNode._();

  final String id = _randomId();
  HttpServer? _server;
  RawDatagramSocket? _udp;
  Timer? _announceTimer;
  String? ip;
  int httpPort = kLocalHttpPort;
  final Map<String, _Peer> peers = {};
  final List<Transfer> transfers = [];
  final List<String> sharedFiles = []; // rutas servidas en /download/<i>
  /// Servidor explorable: carpetas que Mauricio permite ver desde otros
  /// dispositivos, solo lectura o lectura/escritura, PIN opcional.
  final List<String> sharedFolders = [];
  bool exploreWrite = false;
  String explorePin = '';
  // Servicios independientes sobre el mismo HttpServer: encender uno
  // no expone los demás (antes /upload quedaba abierto sin PIN al
  // encender el explorable).
  bool exploreEnabled = false;
  bool uploadEnabled = false;
  bool downloadEnabled = false;
  // v2.0.19: servidor persistente. El interruptor se guarda; al
  // arrancar (app abierta, proceso resucitado o teléfono reiniciado)
  // el servidor vuelve solo si quedó encendido.
  bool _persistedOn = false;
  bool reactivated = false; // volvió solo tras un corte del sistema
  int activeExploreRequests = 0; // conexiones explorando ahora
  String internetCode = ''; // código de sala por internet, si hay
  Timer? _switchWatch;
  DateTime _lastNotifPush = DateTime.fromMillisecondsSinceEpoch(0);
  bool _configLoaded = false;
  Future<void>? _starting;
  String? discoveryError;

  Future<void> _loadConfig() async {
    if (_configLoaded) return;
    _configLoaded = true;
    try {
      final s = await Store.load();
      final cfg = (s['exploreConfig'] as Map?)?.cast<String, dynamic>();
      if (cfg != null) {
        sharedFolders
          ..clear()
          ..addAll(((cfg['folders'] as List?) ?? []).map((e) => '$e'));
        exploreWrite = cfg['write'] == true;
        explorePin = '${cfg['pin'] ?? ''}';
        _persistedOn = cfg['on'] == true;
      }
    } catch (_) {}
  }

  Future<void> saveExploreConfig() async {
    try {
      final s = await Store.load();
      s['exploreConfig'] = {
        'folders': sharedFolders,
        'write': exploreWrite,
        'pin': explorePin,
        'on': exploreEnabled,
      };
      await Store.save(s);
    } catch (_) {}
    _pushNotification();
  }

  Future<void> setService(
      {bool? explore, bool? upload, bool? download}) async {
    if (explore != null) {
      exploreEnabled = explore;
      _persistedOn = explore;
      // v2.0.19: el interruptor se conserva entre cierres y el lado
      // nativo lo conoce (servicio, arranque, botón Detener).
      await saveExploreConfig();
      await KeepAlive.setExploreSwitch(explore);
    }
    if (upload != null) uploadEnabled = upload;
    if (download != null) downloadEnabled = download;
    if (exploreEnabled || uploadEnabled || downloadEnabled) {
      await start();
    } else {
      await stop();
    }
    _pushNotification(force: true);
    _notify();
  }

  /// v2.0.19: al arrancar el proceso (abrir la app, resucitar tras
  /// un corte o reiniciar el teléfono), si el interruptor quedó
  /// encendido el servidor vuelve solo, sin duplicar: start() ya es
  /// idempotente si el servidor sigue vivo en el motor en caché.
  Future<void> restoreExplore() async {
    _registerServerControl();
    await _loadConfig();
    // El lado nativo manda si el usuario detuvo desde la notificación.
    final nativeOn = await KeepAlive.exploreSwitchOn();
    if (_persistedOn && !nativeOn) {
      // Detenido desde la notificación con el proceso muerto.
      _persistedOn = false;
      exploreEnabled = false;
      await saveExploreConfig();
    }
    if (_persistedOn && !exploreEnabled) {
      reactivated = true;
      await setService(explore: true);
    }
    _switchWatch?.cancel();
    _switchWatch = Timer.periodic(const Duration(seconds: 10), (_) async {
      if (!exploreEnabled) return;
      // Red de seguridad: si el botón Detener apagó el interruptor
      // nativo y el canal no llegó, el servidor se apaga aquí.
      if (!await KeepAlive.exploreSwitchOn()) {
        await setService(explore: false);
      }
    });
  }

  void _registerServerControl() {
    const ch = MethodChannel('mauriexplorer/server_control');
    ch.setMethodCallHandler((call) async {
      switch (call.method) {
        case 'stopExplore':
          await setService(explore: false);
          return true;
        case 'startExplore':
          await setService(explore: true);
          return true;
      }
      return null;
    });
  }

  /// Estado vivo para la notificación persistente: dirección,
  /// carpetas compartidas y conexiones en curso.
  void _pushNotification({bool force = false}) {
    if (!exploreEnabled) return;
    final now = DateTime.now();
    if (!force && now.difference(_lastNotifPush).inMilliseconds < 800) {
      return;
    }
    _lastNotifPush = now;
    final parts = <String>[
      if (running) exploreUrl else 'arrancando…',
      '${sharedFolders.length} carpeta(s) compartida(s)',
      activeExploreRequests == 1
          ? '1 conexión ahora'
          : '$activeExploreRequests conexiones ahora',
      if (internetCode.isNotEmpty) 'código internet: $internetCode',
      exploreWrite ? 'lectura y escritura' : 'solo lectura',
    ];
    KeepAlive.updateServerNotification(
        'Servidor explorable activo', parts.join(' · '));
  }
  String get exploreUrl => '${url}explore';
  final ValueNotifier<int> tick = ValueNotifier(0);
  bool get running => _server != null;
  String? lastError;
  String get address => '${ip ?? '?'}:$httpPort';
  String get url => 'http://${ip ?? '127.0.0.1'}:$httpPort/';

  void _notify() => tick.value++;

  Future<void> start() async {
    if (running) return;
    if (_starting != null) return _starting;
    _starting = _startImpl();
    try {
      await _starting;
    } finally {
      _starting = null;
    }
  }

  Future<void> _startImpl() async {
    await _loadConfig();
    lastError = null;
    try {
      ip = await localIp();
      try {
        _server = await HttpServer.bind(InternetAddress.anyIPv4, kLocalHttpPort);
      } catch (_) {
        _server = await HttpServer.bind(InternetAddress.anyIPv4, 0);
      }
    } catch (e) {
      lastError = 'No se pudo iniciar el servidor local: $e';
      _notify();
      return;
    }
    httpPort = _server!.port;
    _server!.listen(_handle, onError: (_) {});
    try {
      _udp = await RawDatagramSocket.bind(
          InternetAddress.anyIPv4, kDiscoveryPort,
          reuseAddress: true, reusePort: true);
      _udp!.broadcastEnabled = true;
      _udp!.listen(_onDatagram);
    } catch (e) {
      _udp = null;
      discoveryError = 'Descubrimiento automático no disponible: usa la '
          'dirección manual o el QR. ($e)';
    }
    _announce();
    _announceTimer =
        Timer.periodic(const Duration(seconds: 3), (_) => _announce());
    // v2.0.5: servicio en primer plano para que Android no mate el servidor.
    await KeepAlive.acquire('local');
    _pushNotification(force: true);
    _notify();
  }

  Future<void> stop() async {
    _announceTimer?.cancel();
    _udp?.close();
    _udp = null;
    await _server?.close(force: true);
    _server = null;
    peers.clear();
    await KeepAlive.release('local');
    _notify();
  }

  void _announce() {
    final now = DateTime.now();
    peers.removeWhere(
        (_, p) => now.difference(p.lastSeen) > const Duration(seconds: 11));
    if (_udp == null) {
      _notify();
      return;
    }
    final msg = utf8.encode(jsonEncode({
      'app': 'MauriExplorerAr',
      'id': id,
      'name': _deviceName(),
      'port': httpPort,
    }));
    try {
      _udp!.send(msg, InternetAddress('255.255.255.255'), kDiscoveryPort);
      // Broadcast dirigido a la subred /24, por si el router filtra el global.
      final myIp = ip;
      if (myIp != null) {
        final parts = myIp.split('.');
        if (parts.length == 4) {
          _udp!.send(
              msg,
              InternetAddress('${parts[0]}.${parts[1]}.${parts[2]}.255'),
              kDiscoveryPort);
        }
      }
    } catch (_) {}
    _notify();
  }

  void _onDatagram(RawSocketEvent event) {
    if (event != RawSocketEvent.read) return;
    final dg = _udp?.receive();
    if (dg == null) return;
    try {
      final m = jsonDecode(utf8.decode(dg.data)) as Map<String, dynamic>;
      if (m['app'] != 'MauriExplorerAr' || m['id'] == id) return;
      final pid = m['id'] as String;
      peers[pid] = _Peer(
          pid,
          (m['name'] ?? 'Dispositivo') as String,
          dg.address.address,
          (m['port'] as num?)?.toInt() ?? kLocalHttpPort,
          DateTime.now());
      _notify();
    } catch (_) {}
  }

  Future<void> _handle(HttpRequest req) async {
    // v2.0.19: conexiones explorando en curso, visibles en la
    // notificación persistente y en la pantalla del servidor.
    final isExplore = req.uri.path == '/explore' ||
        req.uri.path.startsWith('/explore/');
    if (isExplore) {
      activeExploreRequests++;
      _pushNotification();
      _notify();
    }
    try {
      await _handleInner(req);
    } finally {
      if (isExplore) {
        activeExploreRequests =
            activeExploreRequests > 0 ? activeExploreRequests - 1 : 0;
        _pushNotification();
        _notify();
      }
    }
  }

  Future<void> _handleInner(HttpRequest req) async {
    try {
      final path = req.uri.path;
      if (req.method == 'GET' && path == '/') {
        if (!uploadEnabled && !downloadEnabled) {
          req.response.statusCode = HttpStatus.forbidden;
          req.response.write('Servicio no activado');
          await req.response.close();
          return;
        }
        req.response.headers.contentType = ContentType.html;
        req.response.write(_uploadPage());
        await req.response.close();
      } else if (req.method == 'GET' && path == '/ping') {
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode(
            {'app': 'MauriExplorerAr', 'name': _deviceName(), 'id': id}));
        await req.response.close();
      } else if (req.method == 'POST' &&
          (path == '/upload' || path == '/receive')) {
        if (!uploadEnabled) {
          req.response.statusCode = HttpStatus.forbidden;
          req.response.write('Recepción no activada');
          await req.response.close();
          return;
        }
        await _receiveUpload(req);
      } else if (path == '/explore' || path.startsWith('/explore/')) {
        if (!exploreEnabled) {
          req.response.statusCode = HttpStatus.forbidden;
          req.response.write('Servidor explorable apagado');
          await req.response.close();
          return;
        }
        await _serveExplore(req);
      } else if (req.method == 'GET' && path.startsWith('/download/')) {
        if (!downloadEnabled) {
          req.response.statusCode = HttpStatus.forbidden;
          req.response.write('Descargas no activadas');
          await req.response.close();
          return;
        }
        await _serveDownload(req);
      } else {
        req.response.statusCode = HttpStatus.notFound;
        req.response.write('No encontrado');
        await req.response.close();
      }
    } catch (_) {
      try {
        await req.response.close();
      } catch (_) {}
    }
  }


  String _pinToken() {
    var h = 0x811c9dc5;
    for (final b in utf8.encode('mauri:$explorePin')) {
      h = ((h ^ b) * 0x01000193) & 0xffffffff;
    }
    return h.toRadixString(16);
  }

  final Map<String, (int, DateTime)> _pinFails = {};
  bool _pinLocked(HttpRequest req) {
    final ip = req.connectionInfo?.remoteAddress.address ?? '?';
    final rec = _pinFails[ip];
    if (rec == null) return false;
    if (DateTime.now().isAfter(rec.$2)) { _pinFails.remove(ip); return false; }
    return rec.$1 >= 5;
  }
  bool _pinOk(HttpRequest req) {
    if (explorePin.isEmpty) return true;
    if (_pinLocked(req)) return false;
    final ip = req.connectionInfo?.remoteAddress.address ?? '?';
    final given = req.uri.queryParameters['pin'];
    if (given == explorePin) { _pinFails.remove(ip); return true; }
    if (req.cookies.any((c) => c.name == 'mauripin' && c.value == _pinToken())) return true;
    if (given != null) {
      final fails = (_pinFails[ip]?.$1 ?? 0) + 1;
      _pinFails[ip] = (fails, DateTime.now().add(const Duration(minutes: 1)));
    }
    return false;
  }

  String _folderToken(String path) =>
      base64Url.encode(utf8.encode(path)).replaceAll('=', '');

  String? _folderFromToken(String token) {
    for (final f in sharedFolders) {
      if (_folderToken(f) == token) return f;
    }
    return null;
  }

  String _esc(String t) => t.replaceAll('&', '&amp;').replaceAll('<', '&lt;')
      .replaceAll('>', '&gt;').replaceAll('"', '&quot;');

  /// Servidor explorable: lista y descarga SOLO dentro de las carpetas
  /// compartidas; con escritura, sube y borra dentro de ellas. PIN opcional.
  Future<void> _serveExplore(HttpRequest req) async {
    final resp = req.response;
    resp.headers.contentType = ContentType.html;
    if (!_pinOk(req)) {
      resp.statusCode = HttpStatus.unauthorized;
      resp.write('<!DOCTYPE html><html lang="es"><head><meta charset="utf-8">'
          '<meta name="viewport" content="width=device-width,initial-scale=1">'
          '<title>MauriExplorerAr</title><style>body{font-family:sans-serif;'
          'background:#04101F;color:#fff;padding:24px}button{background:#00E5FF;'
          'border:0;padding:12px 20px;border-radius:12px;font-size:16px}'
          'input{padding:12px;border-radius:12px;font-size:18px}</style></head>'
          '<body><h1>MauriExplorerAr</h1><p>${_pinLocked(req) ? 'Demasiados intentos: espera un minuto.' : 'Este servidor pide PIN.'}</p>'
          '<form method="GET" action="/explore"><input name="pin" '
          'inputmode="numeric" placeholder="PIN"><br><br>'
          '<button>Entrar</button></form></body></html>');
      await resp.close();
      return;
    }
    if (explorePin.isNotEmpty) {
      resp.cookies.add(Cookie('mauripin', _pinToken())
        ..path = '/'
        ..httpOnly = true);
    }
    final seg = req.uri.pathSegments; // [explore, token, sub...]
    if (seg.length < 2) {
      final items = sharedFolders.map((f) =>
          '<li>📁 <a href="/explore/${_folderToken(f)}">${_esc(_base(f))}</a></li>').join();
      resp.write('<!DOCTYPE html><html lang="es"><head><meta charset="utf-8">'
          '<meta name="viewport" content="width=device-width,initial-scale=1">'
          '<title>MauriExplorerAr</title><style>body{font-family:sans-serif;'
          'background:#04101F;color:#fff;padding:24px}a{color:#19C2FF;'
          'font-size:18px}li{margin:12px 0}</style></head><body>'
          '<h1>Explorar ${_esc(_deviceName())}</h1>'
          '<p>Creado por Mauricio Flores · ${exploreWrite ? 'lectura y escritura' : 'solo lectura'}</p>'
          '${sharedFolders.isEmpty ? '<p>No hay carpetas compartidas todavía.</p>' : '<ul>$items</ul>'}'
          '</body></html>');
      await resp.close();
      return;
    }
    final root = _folderFromToken(seg[1]);
    if (root == null) {
      resp.statusCode = HttpStatus.notFound;
      resp.write('Carpeta no compartida');
      await resp.close();
      return;
    }
    final rel = seg.skip(2).map(Uri.decodeComponent).join('/');
    if (rel.split('/').contains('..')) {
      resp.statusCode = HttpStatus.forbidden;
      resp.write('Ruta no permitida');
      await resp.close();
      return;
    }
    var target = rel.isEmpty ? root : '$root/$rel';
    // Contención real resolviendo enlaces simbólicos.
    try {
      final realRoot = await Directory(root).resolveSymbolicLinks();
      String realTarget = target;
      if (await FileSystemEntity.type(target) !=
          FileSystemEntityType.notFound) {
        try {
          realTarget = await File(target).resolveSymbolicLinks();
        } catch (_) {
          realTarget = await Directory(target).resolveSymbolicLinks();
        }
      }
      if (realTarget != realRoot && !realTarget.startsWith('$realRoot/')) {
        resp.statusCode = HttpStatus.forbidden;
        resp.write('Ruta no permitida');
        await resp.close();
        return;
      }
      target = realTarget;
    } catch (_) {
      if (target != root && !target.startsWith('$root/')) {
        resp.statusCode = HttpStatus.forbidden;
        await resp.close();
        return;
      }
    }
    // Escritura: subir (POST ?upload=nombre) y borrar (POST ?delete=1)
    if (req.method == 'POST') {
      if (!exploreWrite) {
        resp.statusCode = HttpStatus.forbidden;
        resp.write('Solo lectura');
        await resp.close();
        return;
      }
      final up = req.uri.queryParameters['upload'];
      if (up != null && up.isNotEmpty) {
        final dest = await _uniqueDest(target, _base(up));
        final sink = File(dest).openWrite();
        await for (final chunk in req) { sink.add(chunk); }
        await sink.flush();
        await sink.close();
        resp.write('OK');
        await resp.close();
        _notify();
        return;
      }
      if (req.uri.queryParameters['delete'] == '1' && rel.isNotEmpty) {
        try {
          await deleteEntity(target);
          resp.write('OK');
        } catch (e) {
          resp.statusCode = HttpStatus.internalServerError;
          resp.write('Error al borrar: $e');
        }
        await resp.close();
        _notify();
        return;
      }
      resp.statusCode = HttpStatus.badRequest;
      await resp.close();
      return;
    }
    final type = await FileSystemEntity.type(target);
    if (type == FileSystemEntityType.file) {
      final file = File(target);
      final len = await file.length();
      resp.headers.contentType = ContentType.binary;
      resp.headers.set('Content-Disposition',
          'attachment; filename="${_base(target)}"');
      resp.headers.set('Accept-Ranges', 'bytes');
      // Range: permite reanudar descargas y reproducir vídeo en streaming.
      final range = req.headers.value('range');
      var start = 0;
      var end = len - 1;
      var partial = false;
      if (range != null && range.startsWith('bytes=')) {
        final parts = range.substring(6).split('-');
        final s0 = int.tryParse(parts.first.trim());
        final e0 = parts.length > 1 ? int.tryParse(parts[1].trim()) : null;
        if (s0 != null && s0 >= 0 && s0 < len) {
          start = s0;
          end = (e0 != null && e0 >= start && e0 < len) ? e0 : len - 1;
          partial = true;
        }
      }
      if (partial) {
        resp.statusCode = HttpStatus.partialContent;
        resp.headers.set('Content-Range', 'bytes $start-$end/$len');
      }
      resp.contentLength = end - start + 1;
      await resp.addStream(file.openRead(start, end + 1));
      await resp.close();
      return;
    }
    if (type != FileSystemEntityType.directory) {
      resp.statusCode = HttpStatus.notFound;
      resp.write('No encontrado');
      await resp.close();
      return;
    }
    final entries = <FileSystemEntity>[];
    await for (final e in Directory(target).list(followLinks: false)) {
      if (!_base(e.path).startsWith('.')) entries.add(e);
    }
    entries.sort((a, b) {
      final ad = a is Directory, bd = b is Directory;
      if (ad != bd) return ad ? -1 : 1;
      return _base(a.path).toLowerCase().compareTo(_base(b.path).toLowerCase());
    });
    final buf = StringBuffer('<!DOCTYPE html><html lang="es"><head>'
        '<meta charset="utf-8"><meta name="viewport" '
        'content="width=device-width,initial-scale=1">'
        '<title>${_esc(_base(target))}</title><style>'
        'body{font-family:sans-serif;background:#04101F;color:#fff;padding:24px}'
        'a{color:#19C2FF;font-size:18px}li{margin:12px 0}'
        'button{background:#00E5FF;border:0;padding:10px 18px;border-radius:12px}'
        '</style></head><body><h1>📁 ${_esc(_base(target))}</h1>');
    if (rel.isNotEmpty) {
      final parent = seg.sublist(0, seg.length - 1).join('/');
      buf.write('<p><a href="/$parent">⬆ Subir</a></p>');
    } else {
      buf.write('<p><a href="/explore">⬆ Carpetas compartidas</a></p>');
    }
    buf.write('<ul>');
    for (final e in entries) {
      final name = _base(e.path);
      final href = '/explore/${seg[1]}${rel.isEmpty ? '' : '/$rel'}/${Uri.encodeComponent(name)}';
      buf.write('<li>${e is Directory ? '📁' : '📄'} '
          '<a href="$href">${_esc(name)}</a>');
      if (exploreWrite) {
        buf.write(' <button onclick="if(confirm(\'¿Borrar ${_esc(name)}?\'))'
            'fetch(\'$href?delete=1\',{method:\'POST\'}).then(()=>location.reload())">Borrar</button>');
      }
      buf.write('</li>');
    }
    buf.write('</ul>');
    if (exploreWrite) {
      buf.write('<h3>Subir aquí</h3><input type="file" id="f" multiple><br><br>'
          '<button onclick="send()">Subir</button><p id="s"></p><script>'
          'async function send(){const fs=document.getElementById(\'f\').files;'
          'const s=document.getElementById(\'s\');'
          'for(const file of fs){s.textContent=\'Subiendo \'+file.name;'
          'await fetch(location.pathname+\'?upload=\'+encodeURIComponent(file.name),'
          '{method:\'POST\',body:file});}location.reload();}</script>');
    }
    buf.write('</body></html>');
    resp.write(buf.toString());
    await resp.close();
  }

  String _uploadPage() {
    final items = sharedFiles
        .asMap()
        .entries
        .map((e) =>
            '<li><a href="/download/${e.key}">${_esc(_base(e.value))}</a></li>')
        .join();
    return '''<!DOCTYPE html><html lang="es"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>MauriExplorerAr</title>
<style>body{font-family:sans-serif;background:#04101F;color:#fff;padding:24px}
a{color:#19C2FF}button{background:#19C2FF;border:0;padding:12px 20px;border-radius:12px;font-size:16px}</style>
</head><body><h1>MauriExplorerAr</h1><p>Creado por Mauricio Flores</p>
<p>Enviar archivos a ${_esc(_deviceName())} (se guardan en Descargas/MauriExplorerAr):</p>
<input type="file" id="f" multiple><br><br>
<button onclick="send()">Enviar</button><p id="s"></p>
${sharedFiles.isEmpty ? '' : '<h3>Descargar de este dispositivo</h3><ul>$items</ul>'}
<script>
async function send(){const files=document.getElementById('f').files;
const s=document.getElementById('s');
for(const file of files){s.textContent='Enviando '+file.name+'…';
const r=await fetch('/upload?name='+encodeURIComponent(file.name)+'&size='+file.size,
{method:'POST',body:file});
s.textContent=r.ok?('Enviado: '+file.name):('Error con '+file.name);}
s.textContent='Listo.';}
</script></body></html>''';
  }

  Future<void> _receiveUpload(HttpRequest req) async {
    final name = req.uri.queryParameters['name'] ?? 'archivo';
    final size = int.tryParse(req.uri.queryParameters['size'] ?? '') ??
        req.contentLength;
    final peerIp = req.connectionInfo?.remoteAddress.address ?? '?';
    final t = Transfer(_base(name), size < 0 ? 0 : size,
        sending: false, peer: peerIp);
    transfers.insert(0, t);
    _notify();
    final dest = await _uniqueDest(kDownloadsDir, _base(name));
    final part = '$dest.part';
    final sink = File(part).openWrite();
    var cancelled = false;
    t.onCancel = () => cancelled = true;
    try {
      await for (final chunk in req) {
        if (cancelled || t.cancelled) {
          throw Exception('cancelado');
        }
        sink.add(chunk);
        t.done += chunk.length;
        _notify();
      }
      await sink.flush();
      await sink.close();
      await File(part).rename(dest);
      t.finished = true;
      t.ok = true;
      req.response.write('OK');
    } catch (e) {
      try {
        await sink.close();
      } catch (_) {}
      try {
        await File(part).delete();
      } catch (_) {}
      try {
        await File(dest).delete();
      } catch (_) {}
      t.finished = true;
      t.ok = false;
      if (t.cancelled) {
        // ya marcado como cancelado
      } else {
        t.error = '$e';
      }
      req.response.statusCode = HttpStatus.internalServerError;
      req.response.write('Error');
    }
    await _recordHistory(t);
    _notify();
    try {
      await req.response.close();
    } catch (_) {}
  }

  Future<void> _serveDownload(HttpRequest req) async {
    final idx = int.tryParse(req.uri.path.split('/').last) ?? -1;
    if (idx < 0 || idx >= sharedFiles.length) {
      req.response.statusCode = HttpStatus.notFound;
      await req.response.close();
      return;
    }
    final file = File(sharedFiles[idx]);
    if (!await file.exists()) {
      req.response.statusCode = HttpStatus.notFound;
      await req.response.close();
      return;
    }
    final t = Transfer(_base(file.path), await file.length(),
        sending: true, peer: req.connectionInfo?.remoteAddress.address ?? '?');
    transfers.insert(0, t);
    _notify();
    req.response.headers.contentType = ContentType.binary;
    req.response.headers.set(
        'Content-Disposition', 'attachment; filename="${_base(file.path)}"');
    req.response.contentLength = t.total;
    try {
      await for (final chunk in file.openRead()) {
        if (t.cancelled) throw Exception('cancelado');
        req.response.add(chunk);
        t.done += chunk.length;
        _notify();
      }
      t.finished = true;
      t.ok = true;
    } catch (e) {
      t.finished = true;
      if (!t.cancelled) t.error = '$e';
    }
    await _recordHistory(t);
    _notify();
    try {
      await req.response.close();
    } catch (_) {}
  }

  /// Envía archivos a un dispositivo descubierto (o por IP manual).
  Future<void> sendTo(
      String peerIp, int peerPort, String peerName, List<String> paths) async {
    for (final p in await expandToFiles(paths)) {
      final file = File(p);
      if (!await file.exists()) continue;
      final total = await file.length();
      final t = Transfer(_base(p), total, sending: true, peer: peerName);
      transfers.insert(0, t);
      _notify();
      final client = HttpClient();
      HttpClientRequest? request;
      t.onCancel = () {
        try {
          request?.abort();
        } catch (_) {}
        client.close(force: true);
      };
      try {
        final uri = Uri.parse('http://$peerIp:$peerPort/upload'
            '?name=${Uri.encodeQueryComponent(_base(p))}&size=$total');
        request = await client.postUrl(uri);
        request.headers.contentType = ContentType.binary;
        request.contentLength = total;
        await for (final chunk in file.openRead()) {
          if (t.cancelled) throw Exception('cancelado');
          request.add(chunk);
          t.done += chunk.length;
          _notify();
        }
        final resp = await request.close();
        await resp.drain<void>();
        t.finished = true;
        t.ok = resp.statusCode == HttpStatus.ok;
        if (!t.ok) t.error = 'HTTP ${resp.statusCode}';
      } catch (e) {
        t.finished = true;
        if (!t.cancelled) t.error = '$e';
      } finally {
        client.close(force: true);
      }
      await _recordHistory(t);
      _notify();
    }
  }

  Future<void> _recordHistory(Transfer t) async {
    try {
      final store = await Store.load();
      final hist = ((store['netHistory'] as List?) ?? [])
          .cast<Map<String, dynamic>>()
          .toList();
      hist.insert(0, {
        'name': t.name,
        'size': t.total,
        'sending': t.sending,
        'peer': t.peer,
        'when': DateTime.now().toIso8601String(),
        'ok': t.ok && !t.cancelled,
      });
      store['netHistory'] = hist.take(100).toList();
      await Store.save(store);
    } catch (_) {}
  }
}

Widget _transferTile(Transfer t, VoidCallback refresh) {
  return Padding(
    padding: const EdgeInsets.symmetric(vertical: 4),
    child: Container(
      decoration: card3d(),
      padding: const EdgeInsets.all(12),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          Icon(t.sending ? Icons.upload : Icons.download,
              color: t.sending ? kCyan : kGreen),
          const SizedBox(width: 10),
          Expanded(
              child: Text(t.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontWeight: FontWeight.w600))),
          if (!t.finished)
            IconButton(
              icon: const Icon(Icons.cancel, color: kGold),
              tooltip: 'Cancelar',
              onPressed: () {
                t.cancelled = true;
                t.onCancel?.call();
                refresh();
              },
            )
          else
            Icon(t.ok && !t.cancelled ? Icons.check_circle : Icons.error,
                color: t.ok && !t.cancelled ? kGreen : kGold),
        ]),
        const SizedBox(height: 6),
        LinearProgressIndicator(
            value: t.total > 0 ? t.fraction : null, color: kCyan),
        const SizedBox(height: 4),
        Text('${t.peer} · ${t.statusText}',
            style: const TextStyle(color: Colors.white70, fontSize: 12)),
      ]),
    ),
  );
}

/// Selector de archivos propio (multiselección, apto para TV).
Future<List<String>> pickFiles(BuildContext context,
    {String? initial}) async {
  final start = initial ?? kStorageRoot;
  final result = await Navigator.push<List<String>>(
    context,
    MaterialPageRoute(builder: (_) => _FilePickerScreen(initial: start)),
  );
  return result ?? [];
}

class _FilePickerScreen extends StatefulWidget {
  final String initial;
  const _FilePickerScreen({required this.initial});
  @override
  State<_FilePickerScreen> createState() => _FilePickerState();
}

class _FilePickerState extends State<_FilePickerScreen> {
  late String path;
  List<FileItem> items = [];
  List<(String,String)> roots = const [('/storage/emulated/0','Interno')];
  bool loading = true;
  String? error;
  final Set<String> selected = {};

  StreamSubscription<List<VolumeInfo>>? _volSub;

  @override
  void initState() {
    super.initState();
    path = widget.initial;
    storageRoots().then((r) { if (mounted) setState(() => roots = r); });
    _volSub = Native.volumeEvents.listen((_) async {
      final r = await storageRoots();
      if (mounted) setState(() => roots = r);
    }, onError: (_) {});
    _load();
  }

  @override
  void dispose() {
    _volSub?.cancel();
    super.dispose();
  }

  Future<void> _load() async {
    setState(() { loading = true; error = null; });
    try {
      items = await listDir(path);
    } catch (e) {
      items = [];
      error = '$e';
    }
    if (mounted) setState(() => loading = false);
  }

  void _go(String p) { path = p; _load(); }
  void _up() { if (canGoUp(path, roots)) _go(File(path).parent.path); }

  @override
  Widget build(BuildContext context) {
    final up = canGoUp(path, roots);
    return PopScope(
      canPop: !up,
      onPopInvokedWithResult: (didPop, _) { if (!didPop) _up(); },
      child: Scaffold(
      appBar: AppBar(
        title: const Text('Elegir archivos'),
      ),
      body: Column(children: [
        RootsChips(current: path, onPick: _go),
        Row(children: [
          Padding(
            padding: const EdgeInsets.only(left: 10),
            child: FilledButton.tonalIcon(
              icon: const Icon(Icons.arrow_upward, size: 18),
              label: const Text('Subir'),
              onPressed: up ? _up : null,
            ),
          ),
          Expanded(child: PathCrumbs(path: path, onPick: _go)),
        ]),
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 4, 12, 8),
          child: Row(children: [
            Expanded(
                child: Text(path,
                    style: const TextStyle(color: Colors.white70, fontSize: 12),
                    overflow: TextOverflow.ellipsis)),
            FilledButton.icon(
              icon: const Icon(Icons.check),
              label: Text('Enviar (${selected.length})'),
              onPressed: selected.isEmpty
                  ? null
                  : () => Navigator.pop(context, selected.toList()),
            ),
          ]),
        ),
        Expanded(
          child: loading
              ? const Center(child: CircularProgressIndicator())
              : error != null
                  ? Center(
                      child: Column(mainAxisSize: MainAxisSize.min, children: [
                      const Icon(Icons.lock_outline, size: 48, color: kGold),
                      const SizedBox(height: 10),
                      const Text('No se puede leer esta carpeta'),
                      const SizedBox(height: 12),
                      FilledButton.icon(
                          icon: const Icon(Icons.refresh),
                          label: const Text('Reintentar'),
                          onPressed: _load),
                    ]))
                  : items.isEmpty
                  ? const Center(child: Text('Carpeta vacía'))
                  : ListView.builder(
                      itemCount: items.length,
                      itemBuilder: (_, i) {
                        final it = items[i];
                        final sel = selected.contains(it.path);
                        return Padding(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 10, vertical: 4),
                          child: FocusCard(
                            autofocus: i == 0,
                            onTap: () {
                              if (it.isDir) {
                                path = it.path;
                                _load();
                              } else {
                                setState(() => sel
                                    ? selected.remove(it.path)
                                    : selected.add(it.path));
                              }
                            },
                            child: Row(children: [
                              Icon(
                                  it.isDir
                                      ? Icons.folder
                                      : Icons.insert_drive_file,
                                  color: it.isDir ? kFolder : kCyan,
                                  size: 36),
                              const SizedBox(width: 12),
                              Expanded(
                                child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Text(it.name,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis),
                                      if (!it.isDir)
                                        Text(fmtSize(it.size),
                                            style: const TextStyle(
                                                color: Colors.white70,
                                                fontSize: 12)),
                                    ]),
                              ),
                              if (!it.isDir)
                                Icon(
                                    sel
                                        ? Icons.check_circle
                                        : Icons.circle_outlined,
                                    color: sel ? kGreen : Colors.white54),
                            ]),
                          ),
                        );
                      },
                    ),
        ),
        SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: FilledButton.icon(
              icon: const Icon(Icons.check),
              label: Text('Enviar (${selected.length})'),
              onPressed: selected.isEmpty
                  ? null
                  : () => Navigator.pop(context, selected.toList()),
            ),
          ),
        ),
      ]),
      ),
    );
  }
}

/// Historial de transferencias (persistido en Store).
class TransferHistory extends StatefulWidget {
  const TransferHistory({super.key});
  @override
  State<TransferHistory> createState() => _TransferHistoryState();
}

class _TransferHistoryState extends State<TransferHistory> {
  late final Future<Map<String, dynamic>> _storeFuture = Store.load();
  @override
  Widget build(BuildContext context) {
    return FutureBuilder<Map<String, dynamic>>(
      future: _storeFuture,
      builder: (c, s) {
        final hist = ((s.data?['netHistory'] as List?) ?? [])
            .cast<Map<String, dynamic>>();
        if (hist.isEmpty) {
          return const Text('Sin transferencias todavía',
              style: TextStyle(color: Colors.white70));
        }
        return Column(
          children: [
            for (final h in hist.take(20))
              ListTile(
                dense: true,
                leading: Icon(
                    h['sending'] == true ? Icons.upload : Icons.download,
                    color: h['ok'] == true ? kGreen : kGold),
                title: Text('${h['name']}',
                    maxLines: 1, overflow: TextOverflow.ellipsis),
                subtitle: Text(
                    '${fmtSize((h['size'] as num?)?.toInt() ?? 0)} · ${h['peer']} · '
                    '${(h['when'] as String? ?? '').replaceFirst('T', ' ').split('.').first}'),
              ),
          ],
        );
      },
    );
  }
}

/// PasaArchivos en red local: descubrimiento + QR + enviar/recibir.
class LocalPasaScreen extends StatefulWidget {
  final List<String> sendPaths;
  const LocalPasaScreen({super.key, this.sendPaths = const []});
  @override
  State<LocalPasaScreen> createState() => _LocalPasaState();
}

class _LocalPasaState extends State<LocalPasaScreen> {
  final node = LocalNode.instance;
  late List<String> toSend;
  final manualCtrl = TextEditingController();

  @override
  void initState() {
    super.initState();
    toSend = [...widget.sendPaths];
    node.tick.addListener(_refresh);
    node.setService(upload: true, download: true);
  }

  void _refresh() {
    if (mounted) setState(() {});
  }

  void _msg(String m) =>
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(m)));

  @override
  void dispose() {
    node.tick.removeListener(_refresh);
    node.setService(upload: false, download: false);
    manualCtrl.dispose();
    super.dispose();
  }

  Future<void> _chooseFiles() async {
    final files = await pickFiles(context);
    if (files.isNotEmpty) setState(() => toSend = files);
  }

  Future<void> _sendToPeer(_Peer peer) async {
    if (toSend.isEmpty) {
      await _chooseFiles();
      if (toSend.isEmpty) return;
    }
    unawaited(node.sendTo(peer.ip, peer.port, peer.name, [...toSend]));
    if (mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('Enviando a ${peer.name}…')));
    }
  }

  Future<void> _sendManual() async {
    var text = manualCtrl.text.trim();
    if (text.isEmpty) {
      _msg('Escribe la dirección del otro dispositivo (IP o IP:puerto)');
      return;
    }
    if (!text.contains(':')) text = '$text:$kLocalHttpPort';
    final parts = text.split(':');
    final port = int.tryParse(parts.last);
    final ip = parts.take(parts.length - 1).join(':');
    final ipOk = RegExp(r'^\d{1,3}(\.\d{1,3}){3}$').hasMatch(ip) &&
        ip.split('.').every((o) => (int.tryParse(o) ?? 999) <= 255);
    if (!ipOk || port == null || port < 1 || port > 65535) {
      _msg('Dirección no válida: usa el formato 192.168.1.50 o 192.168.1.50:48123');
      return;
    }
    if (toSend.isEmpty) {
      await _chooseFiles();
      if (toSend.isEmpty) return;
    }
    unawaited(node.sendTo(ip, port, ip, [...toSend]));
    _msg('Enviando a $ip…');
  }

  @override
  Widget build(BuildContext context) {
    final peers = node.peers.values.toList()
      ..sort((a, b) => a.name.compareTo(b.name));
    return Scaffold(
      appBar: AppBar(
        title: const Text('PasaArchivos · Red local'),
        actions: [
          IconButton(
            icon: Icon(node.running ? Icons.wifi : Icons.wifi_off),
            tooltip: node.running ? 'Detener servidor' : 'Iniciar servidor',
            onPressed: () async {
              if (node.running) {
                await node.stop();
              } else {
                await node.start();
              }
              _refresh();
            },
          ),
        ],
      ),
      body: ListView(padding: const EdgeInsets.all(16), children: [
        Container(
          decoration: card3d(),
          padding: const EdgeInsets.all(16),
          child: Column(children: [
            Text('Este dispositivo: ${_deviceName()}',
                style:
                    const TextStyle(fontSize: 17, fontWeight: FontWeight.bold)),
            const SizedBox(height: 4),
            Text(
                node.running
                    ? 'Recibiendo en ${node.address}\n'
                        'Los archivos llegan a Descargas/MauriExplorerAr'
                    : 'Servidor detenido',
                textAlign: TextAlign.center,
                style: const TextStyle(color: Colors.white70)),
            if (node.running) ...[
              const SizedBox(height: 14),
              Container(
                color: Colors.white,
                padding: const EdgeInsets.all(10),
                child: QrImageView(data: node.url, size: 190),
              ),
              const SizedBox(height: 8),
              SelectableText(node.url,
                  style: const TextStyle(
                      color: kCyan, fontWeight: FontWeight.w700)),
              const SizedBox(height: 8),
              CopyShareButtons(
                copyText: node.url,
                shareText: 'Envíame archivos con MauriExplorerAr en esta '
                    'dirección (misma WiFi): ${node.url}',
              ),
              const SizedBox(height: 8),
              const Text(
                  'Escanea el QR desde otro móvil/PC de la misma WiFi '
                  'para enviar o descargar archivos.',
                  textAlign: TextAlign.center,
                  style: TextStyle(color: Colors.white70, fontSize: 12)),
            ],
          ]),
        ),
        if (node.lastError != null) ...[
          const SizedBox(height: 14),
          Container(
            decoration: card3d(accent: kRed),
            padding: const EdgeInsets.all(14),
            child: Column(children: [
              Text(node.lastError!,
                  textAlign: TextAlign.center,
                  style: const TextStyle(color: kRed, fontWeight: FontWeight.w700)),
              const SizedBox(height: 10),
              FilledButton.icon(
                icon: const Icon(Icons.refresh),
                label: const Text('Reintentar'),
                onPressed: () async { await node.start(); _refresh(); },
              ),
            ]),
          ),
        ],
        const SizedBox(height: 18),
        Row(children: [
          const Expanded(
            child: Text('Archivos para enviar',
                style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
          ),
          FilledButton.icon(
            icon: const Icon(Icons.folder_open),
            label: const Text('Elegir'),
            onPressed: _chooseFiles,
          ),
        ]),
        if (toSend.isEmpty)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 8),
            child: Text('Ninguno elegido todavía',
                style: TextStyle(color: Colors.white70)),
          )
        else
          for (final p in toSend)
            ListTile(
              dense: true,
              leading: const Icon(Icons.insert_drive_file, color: kCyan),
              title:
                  Text(_base(p), maxLines: 1, overflow: TextOverflow.ellipsis),
              trailing: IconButton(
                icon: const Icon(Icons.close),
                onPressed: () => setState(() => toSend.remove(p)),
              ),
            ),
        const SizedBox(height: 14),
        const Text('Dispositivos cercanos',
            style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
        const SizedBox(height: 6),
        if (peers.isEmpty)
          Text(
              node.discoveryError ??
                  'Buscando… abre MauriExplorerAr (Red local) en el otro '
                      'dispositivo, conectado a la misma WiFi.',
              style: TextStyle(
                  color: node.discoveryError != null
                      ? kGold
                      : Colors.white70))
        else
          for (final peer in peers)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: FocusCard(
                onTap: () => _sendToPeer(peer),
                child: Row(children: [
                  const Icon(Icons.devices, color: kGreen, size: 40),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(peer.name,
                              style:
                                  const TextStyle(fontWeight: FontWeight.bold)),
                          Text('${peer.ip}:${peer.port} · toca para enviar',
                              style: const TextStyle(color: Colors.white70)),
                        ]),
                  ),
                  const Icon(Icons.send, color: kCyan),
                ]),
              ),
            ),
        const SizedBox(height: 14),
        Row(children: [
          Expanded(
            child: TextField(
              controller: manualCtrl,
              decoration: const InputDecoration(
                labelText: 'Dirección manual (IP:puerto)',
                hintText: '192.168.1.50:48124',
                border: OutlineInputBorder(),
              ),
              keyboardType: TextInputType.url,
            ),
          ),
          const SizedBox(width: 10),
          FilledButton(onPressed: _sendManual, child: const Text('Enviar')),
        ]),
        if (node.transfers.isNotEmpty) ...[
          const SizedBox(height: 18),
          const Text('Transferencias',
              style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
          for (final t in node.transfers.take(10)) _transferTile(t, _refresh),
        ],
        const SizedBox(height: 18),
        const Text('Historial',
            style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
        const TransferHistory(),
      ]),
    );
  }
}

Future<void> _recordNetHistory(Transfer t) async {
  try {
    final store = await Store.load();
    final hist = ((store['netHistory'] as List?) ?? [])
        .cast<Map<String, dynamic>>()
        .toList();
    hist.insert(0, {
      'name': t.name,
      'size': t.total,
      'sending': t.sending,
      'peer': t.peer,
      'when': DateTime.now().toIso8601String(),
      'ok': t.ok && !t.cancelled,
    });
    store['netHistory'] = hist.take(100).toList();
    await Store.save(store);
  } catch (_) {}
}

/// PasaArchivos por internet: sala en el Worker de Cloudflare +
/// transferencia directa WebRTC (mismo protocolo que la web y la APK
/// de PasaArchivos, compatible con ambas).
class InternetPasaScreen extends StatefulWidget {
  final List<String> sendPaths;
  const InternetPasaScreen({super.key, this.sendPaths = const []});
  @override
  State<InternetPasaScreen> createState() => _InternetPasaState();
}

class _InternetPasaState extends State<InternetPasaScreen> {
  String workerUrl = kDefaultWorkerUrl;
  String? code;
  String status = 'Crea una sala o únete con un código.';
  bool connected = false;
  bool busy = false;
  late List<String> toSend;
  final codeCtrl = TextEditingController();
  final List<Transfer> transfers = [];

  WebSocket? _ws;
  RTCPeerConnection? _pc;
  RTCDataChannel? _dc;
  Timer? _pingTimer;
  bool _remoteSet = false;
  final List<RTCIceCandidate> _pendingIce = [];

  // Envío en curso
  Transfer? _sending;
  int _acked = 0;
  bool _peerPaused = false;
  bool _localPaused = false;
  bool _recvPausedLocal = false;
  Completer<void>? _readyWait;
  Completer<void>? _receivedWait;
  final List<String> _sendQueue = [];

  // Recepción en curso
  Transfer? _receiving;
  IOSink? _recvSink;
  String? _recvDest;
  int _lastAckBytes = 0;
  DateTime _lastAckAt = DateTime.now();

  @override
  void initState() {
    super.initState();
    KeepAlive.acquire('pasa-internet');
    toSend = [...widget.sendPaths];
    Store.load().then((s) {
      final saved = s['pasaWorkerUrl'] as String?;
      if (saved != null && saved.isNotEmpty && mounted) {
        setState(() => workerUrl = saved);
      }
    });
  }

  @override
  void dispose() {
    KeepAlive.release('pasa-internet');
    _pingTimer?.cancel();
    _dc?.close();
    _pc?.close();
    _ws?.close();
    codeCtrl.dispose();
    super.dispose();
  }

  void _setStatus(String s) {
    if (mounted) setState(() => status = s);
  }

  Future<void> _editWorkerUrl() async {
    final ctrl = TextEditingController(text: workerUrl);
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('Servidor PasaArchivos (Cloudflare)'),
        content: TextField(
          controller: ctrl,
          decoration: const InputDecoration(
            labelText: 'URL del Worker',
            hintText: kDefaultWorkerUrl,
            border: OutlineInputBorder(),
          ),
          keyboardType: TextInputType.url,
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(c, false),
              child: const Text('Cancelar')),
          TextButton(
              onPressed: () {
                ctrl.text = kDefaultWorkerUrl;
                Navigator.pop(c, true);
              },
              child: const Text('Restablecer')),
          FilledButton(
              onPressed: () => Navigator.pop(c, true),
              child: const Text('Guardar')),
        ],
      ),
    );
    if (ok == true) {
      var url = ctrl.text.trim();
      while (url.endsWith('/')) {
        url = url.substring(0, url.length - 1);
      }
      final uri = Uri.tryParse(url);
      if (url.isEmpty ||
          uri == null ||
          !(uri.scheme == 'https' || uri.scheme == 'http') ||
          uri.host.isEmpty) {
        _setStatus('URL no válida: debe empezar por https:// y tener un '
            'servidor. Se mantiene la anterior.');
        return;
      }
      setState(() => workerUrl = url);
      final store = await Store.load();
      store['pasaWorkerUrl'] = url;
      await Store.save(store);
    }
  }

  Future<Map<String, dynamic>> _httpJson(String method, String path) async {
    final client = HttpClient();
    try {
      final req = method == 'POST'
          ? await client.postUrl(Uri.parse('$workerUrl$path'))
          : await client.getUrl(Uri.parse('$workerUrl$path'));
      final resp = await req.close();
      final body = await resp.transform(utf8.decoder).join();
      if (resp.statusCode != HttpStatus.ok) {
        throw Exception('HTTP ${resp.statusCode}: $body');
      }
      return jsonDecode(body) as Map<String, dynamic>;
    } finally {
      client.close(force: true);
    }
  }

  Future<void> _createRoom() async {
    setState(() => busy = true);
    try {
      final res = await _httpJson('POST', '/api/rooms');
      final newCode = (res['code'] as String).toUpperCase();
      await _joinRoom(newCode);
    } catch (e) {
      _setStatus('No se pudo crear la sala: $e');
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> _joinRoom(String roomCode) async {
    roomCode = roomCode.trim().toUpperCase();
    if (roomCode.length < 4) {
      _setStatus('Escribe el código de la sala.');
      return;
    }
    setState(() {
      busy = true;
      code = roomCode;
      connected = false;
    });
    _setStatus('Entrando en la sala $roomCode…');
    try {
      await _closePeer();
      final wsBase = workerUrl
          .replaceFirst('https://', 'wss://')
          .replaceFirst('http://', 'ws://');
      _ws = await WebSocket.connect(
          '$wsBase/api/rooms/$roomCode/ws?cid=${_randomId()}');
      _ws!.listen(_onSignal,
          onError: (Object e) => _setStatus('Señalización: $e'),
          onDone: () {
            if (!connected) _setStatus('Señalización cerrada.');
          });
      _pingTimer?.cancel();
      _pingTimer = Timer.periodic(const Duration(seconds: 25), (_) {
        try {
          _ws?.add(jsonEncode({'type': 'ping'}));
        } catch (_) {}
      });
      _setStatus('En la sala $roomCode. Esperando al otro dispositivo…');
    } catch (e) {
      _setStatus('No se pudo entrar en la sala: $e');
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> _closePeer() async {
    _pingTimer?.cancel();
    try {
      await _dc?.close();
    } catch (_) {}
    try {
      await _pc?.close();
    } catch (_) {}
    try {
      await _ws?.close();
    } catch (_) {}
    _dc = null;
    _pc = null;
    _ws = null;
    _remoteSet = false;
    _pendingIce.clear();
    connected = false;
  }

  void _sendSignal(Map<String, dynamic> msg) {
    try {
      _ws?.add(jsonEncode(msg));
    } catch (_) {}
  }

  Future<RTCPeerConnection> _ensurePc() async {
    if (_pc != null) return _pc!;
    List<dynamic> iceServers = [
      {
        'urls': [
          'stun:stun.cloudflare.com:3478',
          'stun:stun.l.google.com:19302'
        ]
      }
    ];
    try {
      final res = await _httpJson('GET', '/api/ice');
      if (res['iceServers'] is List) {
        iceServers = res['iceServers'] as List;
      }
    } catch (_) {
      // Solo STUN: puede fallar en redes que bloquean el directo.
    }
    final pc = await createPeerConnection({
      'iceServers': iceServers,
      'sdpSemantics': 'unified-plan',
    });
    pc.onIceCandidate = (candidate) {
      if (candidate.candidate == null || candidate.candidate!.isEmpty) return;
      _sendSignal({
        'type': 'ice',
        'candidate': {
          'candidate': candidate.candidate,
          'sdpMid': candidate.sdpMid,
          'sdpMLineIndex': candidate.sdpMLineIndex,
        },
      });
    };
    pc.onDataChannel = (channel) => _setupChannel(channel);
    pc.onConnectionState = (state) {
      if (state == RTCPeerConnectionState.RTCPeerConnectionStateFailed) {
        _setStatus('La conexión directa falló (red bloqueada). '
            'Prueba en la misma WiFi o con otra red.');
      }
    };
    _pc = pc;
    return pc;
  }

  void _setupChannel(RTCDataChannel channel) {
    _dc = channel;
    channel.onDataChannelState = (state) {
      final open = state == RTCDataChannelState.RTCDataChannelOpen;
      if (mounted) {
        setState(() => connected = open);
      }
      if (open) {
        _setStatus('¡Conectados! Ya puedes enviar archivos.');
        _pumpQueue();
      } else if (state == RTCDataChannelState.RTCDataChannelClosed) {
        _setStatus('Canal cerrado.');
      }
    };
    channel.onMessage = _onDataMessage;
  }

  Future<void> _onSignal(dynamic data) async {
    Map<String, dynamic> msg;
    try {
      msg = jsonDecode(data as String) as Map<String, dynamic>;
    } catch (_) {
      return;
    }
    switch (msg['type']) {
      case 'joined':
        _setStatus((msg['peers'] as num? ?? 1) >= 2
            ? 'El otro dispositivo ya está en la sala, conectando…'
            : 'En la sala ${code ?? ''}. Esperando al otro dispositivo…');
        break;
      case 'pong':
        break;
      case 'peer-joined':
        if (connected) return;
        _setStatus('El otro dispositivo ha entrado, conectando…');
        final pc = await _ensurePc();
        final init = RTCDataChannelInit()..ordered = true;
        final channel = await pc.createDataChannel('archivos', init);
        _setupChannel(channel);
        final offer = await pc.createOffer();
        await pc.setLocalDescription(offer);
        _sendSignal({
          'type': 'offer',
          'sdp': {'type': offer.type, 'sdp': offer.sdp},
        });
        break;
      case 'offer':
        final pc = await _ensurePc();
        final sdp = msg['sdp'] as Map<String, dynamic>;
        await pc.setRemoteDescription(RTCSessionDescription(
            sdp['sdp'] as String?, sdp['type'] as String?));
        _remoteSet = true;
        await _flushIce();
        final answer = await pc.createAnswer();
        await pc.setLocalDescription(answer);
        _sendSignal({
          'type': 'answer',
          'sdp': {'type': answer.type, 'sdp': answer.sdp},
        });
        break;
      case 'answer':
        final pc = await _ensurePc();
        final sdp = msg['sdp'] as Map<String, dynamic>;
        await pc.setRemoteDescription(RTCSessionDescription(
            sdp['sdp'] as String?, sdp['type'] as String?));
        _remoteSet = true;
        await _flushIce();
        break;
      case 'ice':
        final c = msg['candidate'] as Map<String, dynamic>?;
        if (c == null) return;
        final candidate = RTCIceCandidate(
          c['candidate'] as String?,
          c['sdpMid'] as String?,
          (c['sdpMLineIndex'] as num?)?.toInt(),
        );
        if (_pc == null || !_remoteSet) {
          _pendingIce.add(candidate);
        } else {
          try {
            await _pc!.addCandidate(candidate);
          } catch (_) {}
        }
        break;
      case 'peer-left':
        if (!connected) _setStatus('El otro dispositivo ha salido de la sala.');
        break;
      case 'room-expired':
        _setStatus('La sala ha caducado. Crea una nueva.');
        break;
    }
  }

  Future<void> _flushIce() async {
    if (_pc == null) return;
    for (final c in _pendingIce) {
      try {
        await _pc!.addCandidate(c);
      } catch (_) {}
    }
    _pendingIce.clear();
  }

  void _dcControl(Map<String, dynamic> msg) {
    try {
      _dc?.send(RTCDataChannelMessage(jsonEncode(msg)));
    } catch (_) {}
  }

  Future<void> _chooseAndSend() async {
    if (toSend.isEmpty) {
      final files = await pickFiles(context);
      if (files.isEmpty) return;
      setState(() => toSend = files);
    }
    _sendQueue.addAll(toSend);
    setState(() => toSend = []);
    if (connected) {
      _pumpQueue();
    } else {
      _setStatus('Archivos en cola: se enviarán al conectar.');
    }
  }

  Future<void> _pumpQueue() async {
    if (_sending != null || !connected || _sendQueue.isEmpty) return;
    final path = _sendQueue.removeAt(0);
    await _sendFile(path);
    _pumpQueue();
  }

  Future<void> _sendFile(String path) async {
    final file = File(path);
    if (!await file.exists()) return;
    final total = await file.length();
    final t =
        Transfer(_base(path), total, sending: true, peer: 'Sala ${code ?? ''}');
    transfers.insert(0, t);
    _sending = t;
    _acked = 0;
    _peerPaused = false;
    _localPaused = false;
    t.onCancel = () => _dcControl({'t': 'file-cancel'});
    if (mounted) setState(() {});
    _readyWait = Completer<void>();
    _receivedWait = Completer<void>();
    _dcControl(
        {'t': 'file-meta', 'name': _base(path), 'size': total, 'mime': ''});
    try {
      await _readyWait!.future.timeout(const Duration(seconds: 60));
      final raf = await file.open();
      const chunkSize = 64 * 1024;
      var sent = 0;
      try {
        while (sent < total) {
          if (t.cancelled) {
            _dcControl({'t': 'file-cancel'});
            break;
          }
          // Ventana por acuses: máximo 4 MB sin confirmar por el receptor.
          while ((_peerPaused ||
                  _localPaused ||
                  sent - _acked > 4 * 1024 * 1024) &&
              !t.cancelled &&
              connected) {
            await Future<void>.delayed(const Duration(milliseconds: 30));
          }
          if (!connected) throw Exception('canal cerrado');
          final toRead = min(chunkSize, total - sent);
          final buffer = Uint8List(toRead);
          final read = await raf.readInto(buffer);
          if (read <= 0) break;
          _dc!.send(RTCDataChannelMessage.fromBinary(read == toRead
              ? buffer
              : Uint8List.sublistView(buffer, 0, read)));
          sent += read;
          t.done = _acked;
          if (mounted) setState(() {});
        }
      } finally {
        await raf.close();
      }
      if (!t.cancelled) {
        _dcControl({'t': 'file-done'});
        var confirmed = true;
        await _receivedWait!.future.timeout(const Duration(seconds: 60),
            onTimeout: () {
          confirmed = false;
        });
        if (t.cancelled) {
          // cancelado por el receptor mientras esperábamos
        } else if (confirmed && _acked >= total) {
          t.done = total;
          t.ok = true;
        } else {
          t.error = 'Sin confirmación completa del receptor '
              '(${fmtSize(_acked)} de ${fmtSize(total)})';
        }
      }
    } catch (e) {
      if (!t.cancelled) t.error = '$e';
    }
    t.finished = true;
    _sending = null;
    await _recordNetHistory(t);
    if (mounted) setState(() {});
  }

  Future<void> _onDataMessage(RTCDataChannelMessage message) async {
    if (!message.isBinary) {
      Map<String, dynamic> msg;
      try {
        msg = jsonDecode(message.text) as Map<String, dynamic>;
      } catch (_) {
        return;
      }
      switch (msg['t']) {
        case 'file-meta':
          final name = _base((msg['name'] ?? 'archivo') as String);
          final size = (msg['size'] as num?)?.toInt() ?? 0;
          final t =
              Transfer(name, size, sending: false, peer: 'Sala ${code ?? ''}');
          transfers.insert(0, t);
          _receiving = t;
          _recvDest = await _uniqueDest(kDownloadsDir, name);
          _recvSink = File('${_recvDest!}.part').openWrite();
          _lastAckBytes = 0;
          _lastAckAt = DateTime.now();
          t.onCancel = () => _dcControl({'t': 'file-cancel'});
          _setStatus('Recibiendo $name…');
          if (mounted) setState(() {});
          _dcControl({'t': 'ready', 'ack': true});
          break;
        case 'ready':
          if (_readyWait != null && !_readyWait!.isCompleted) {
            _readyWait!.complete();
          }
          break;
        case 'ack':
          final received = (msg['received'] as num?)?.toInt() ?? 0;
          if (received > _acked) {
            _acked = received;
            if (_sending != null) {
              _sending!.done = min(_acked, _sending!.total);
              if (mounted) setState(() {});
            }
          }
          break;
        case 'received':
          if (_receivedWait != null && !_receivedWait!.isCompleted) {
            _receivedWait!.complete();
          }
          break;
        case 'file-done':
          final t = _receiving;
          await _recvSink?.flush();
          await _recvSink?.close();
          _recvSink = null;
          if (t != null && _recvDest != null) {
            final part = File('${_recvDest!}.part');
            final got = await part.exists() ? await part.length() : 0;
            t.finished = true;
            if (got == t.total) {
              await part.rename(_recvDest!);
              t.done = t.total;
              t.ok = true;
              _setStatus('Recibido ${t.name} en Descargas/MauriExplorerAr');
            } else {
              try {
                await part.delete();
              } catch (_) {}
              try {
                await File(_recvDest!).delete();
              } catch (_) {}
              t.error = 'Archivo incompleto: llegaron ${fmtSize(got)} '
                  'de ${fmtSize(t.total)}';
              _setStatus('Recepción incompleta de ${t.name}');
            }
            await _recordNetHistory(t);
          }
          _receiving = null;
          _dcControl({'t': 'received'});
          if (mounted) setState(() {});
          break;
        case 'file-cancel':
          final t = _receiving;
          try {
            await _recvSink?.close();
          } catch (_) {}
          _recvSink = null;
          if (_recvDest != null) {
            try {
              await File('${_recvDest!}.part').delete();
            } catch (_) {}
            try {
              await File(_recvDest!).delete();
            } catch (_) {}
          }
          if (t != null) {
            t.finished = true;
            t.cancelled = true;
            await _recordNetHistory(t);
          }
          _receiving = null;
          // Si éramos el emisor, el receptor canceló: desbloquear la
          // espera de acuses/confirmación (antes quedaba colgado).
          if (_sending != null) {
            _sending!.cancelled = true;
            if (_readyWait != null && !_readyWait!.isCompleted) {
              _readyWait!.complete();
            }
            if (_receivedWait != null && !_receivedWait!.isCompleted) {
              _receivedWait!.complete();
            }
          }
          _setStatus('El otro canceló la transferencia.');
          if (mounted) setState(() {});
          break;
        case 'pause':
          _peerPaused = true;
          break;
        case 'resume':
          _peerPaused = false;
          break;
      }
      return;
    }
    // Trozo binario del archivo que llega.
    final t = _receiving;
    if (t == null || _recvSink == null) return;
    if (t.cancelled) return;
    final bytes = message.binary as Uint8List;
    _recvSink!.add(bytes);
    t.done += bytes.length;
    final now = DateTime.now();
    if (t.done - _lastAckBytes >= 512 * 1024 ||
        now.difference(_lastAckAt).inMilliseconds >= 250) {
      _lastAckBytes = t.done;
      _lastAckAt = now;
      _dcControl({'t': 'ack', 'received': t.done});
    }
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final busy = _sending != null || _receiving != null || _sendQueue.isNotEmpty;
    return PopScope(
      canPop: !busy,
      onPopInvokedWithResult: (didPop, _) async {
        if (didPop) return;
        final ok = await showDialog<bool>(
          context: context,
          builder: (c) => AlertDialog(
            title: const Text('Transferencia en curso'),
            content: const Text('Hay una transferencia en curso o en cola. Si sales, se interrumpirá. ¿Salir de todas formas?'),
            actions: [
              TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('Seguir aquí')),
              FilledButton(onPressed: () => Navigator.pop(c, true), child: const Text('Salir')),
            ],
          ),
        );
        if (ok == true && context.mounted) Navigator.pop(context);
      },
      child: Scaffold(
      appBar: AppBar(
        title: const Text('PasaArchivos · Internet'),
        actions: [
          IconButton(
            icon: const Icon(Icons.settings),
            tooltip: 'URL del Worker de Cloudflare',
            onPressed: _editWorkerUrl,
          ),
        ],
      ),
      body: ListView(padding: const EdgeInsets.all(16), children: [
        Container(
          decoration: card3d(),
          padding: const EdgeInsets.all(16),
          child: Column(children: [
            Icon(connected ? Icons.link : Icons.link_off,
                size: 48, color: connected ? kGreen : kGold),
            const SizedBox(height: 8),
            Text(status, textAlign: TextAlign.center),
            const SizedBox(height: 6),
            Text('Servidor: $workerUrl',
                textAlign: TextAlign.center,
                style: const TextStyle(color: Colors.white54, fontSize: 12)),
            if (code != null) ...[
              const SizedBox(height: 14),
              Text(code!,
                  style: const TextStyle(
                      fontSize: 42,
                      fontWeight: FontWeight.bold,
                      letterSpacing: 6,
                      color: kCyan)),
              const SizedBox(height: 10),
              Container(
                color: Colors.white,
                padding: const EdgeInsets.all(10),
                child: QrImageView(data: '$workerUrl/#$code', size: 190),
              ),
              const SizedBox(height: 8),
              const Text(
                  'Comparte el código o el QR: el otro dispositivo entra '
                  'en la sala y el archivo va directo entre ambos.',
                  textAlign: TextAlign.center,
                  style: TextStyle(color: Colors.white70, fontSize: 12)),
            ],
          ]),
        ),
        const SizedBox(height: 16),
        Row(children: [
          Expanded(
            child: FilledButton.icon(
              icon: const Icon(Icons.meeting_room),
              label: const Text('Crear sala'),
              onPressed: busy ? null : _createRoom,
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: TextField(
              controller: codeCtrl,
              textCapitalization: TextCapitalization.characters,
              decoration: const InputDecoration(
                labelText: 'Código de sala',
                border: OutlineInputBorder(),
              ),
              onSubmitted: (v) => _joinRoom(v),
            ),
          ),
          const SizedBox(width: 8),
          FilledButton(
            onPressed: busy ? null : () => _joinRoom(codeCtrl.text),
            child: const Text('Unirse'),
          ),
        ]),
        const SizedBox(height: 18),
        Row(children: [
          const Expanded(
            child: Text('Archivos para enviar',
                style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
          ),
          FilledButton.icon(
            icon: const Icon(Icons.send),
            label: Text(toSend.isEmpty ? 'Elegir y enviar' : 'Enviar'),
            onPressed: _chooseAndSend,
          ),
        ]),
        for (final p in toSend)
          ListTile(
            dense: true,
            leading: const Icon(Icons.insert_drive_file, color: kCyan),
            title: Text(_base(p), maxLines: 1, overflow: TextOverflow.ellipsis),
            trailing: IconButton(
              icon: const Icon(Icons.close),
              onPressed: () => setState(() => toSend.remove(p)),
            ),
          ),
        if (_sending != null || _receiving != null) ...[
          const SizedBox(height: 10),
          Wrap(spacing: 10, children: [
            if (_sending != null)
              FilledButton.icon(
                icon: Icon(_localPaused ? Icons.play_arrow : Icons.pause),
                label: Text(_localPaused ? 'Reanudar envío' : 'Pausar envío'),
                onPressed: () => setState(() => _localPaused = !_localPaused),
              ),
            if (_receiving != null)
              FilledButton.icon(
                icon: Icon(_recvPausedLocal ? Icons.play_arrow : Icons.pause),
                label: Text(_recvPausedLocal
                    ? 'Reanudar recepción'
                    : 'Pausar recepción'),
                onPressed: () {
                  setState(() => _recvPausedLocal = !_recvPausedLocal);
                  _dcControl({'t': _recvPausedLocal ? 'pause' : 'resume'});
                },
              ),
          ]),
        ],
        if (transfers.isNotEmpty) ...[
          const SizedBox(height: 18),
          const Text('Transferencias',
              style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
          for (final t in transfers.take(10))
            _transferTile(t, () => setState(() {})),
        ],
        const SizedBox(height: 18),
        const Text('Historial',
            style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
        const TransferHistory(),
      ]),
      ),
    );
  }
}



/// Tarjeta «Mantener activa en segundo plano» (v2.0.5): con un servidor
/// encendido la app se mantiene con su notificación persistente; además
/// comprueba la exención de optimización de batería y abre el ajuste del
/// sistema si falta, para que Android (o la marca del móvil) no la duerma.
class BackgroundKeepAliveCard extends StatefulWidget {
  const BackgroundKeepAliveCard({super.key});
  @override
  State<BackgroundKeepAliveCard> createState() =>
      _BackgroundKeepAliveCardState();
}

class _BackgroundKeepAliveCardState extends State<BackgroundKeepAliveCard>
    with WidgetsBindingObserver {
  bool? _exempt; // null = comprobando

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _check();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Al volver del ajuste del sistema, refrescar el estado.
    if (state == AppLifecycleState.resumed) _check();
  }

  Future<void> _check() async {
    final v = await KeepAlive.batteryExempt();
    if (mounted) setState(() => _exempt = v);
  }

  @override
  Widget build(BuildContext context) {
    final exempt = _exempt;
    return Container(
      decoration: card3d(),
      padding: const EdgeInsets.all(16),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        if (KeepAlive.lastError != null) ...[
          Text(KeepAlive.lastError!,
              style: const TextStyle(color: kRed, fontWeight: FontWeight.w700)),
          const SizedBox(height: 10),
        ],
        Row(children: [
          Icon(exempt == true ? Icons.battery_charging_full : Icons.battery_alert,
              color: exempt == true ? kFolder : kGold, size: 32),
          const SizedBox(width: 12),
          const Expanded(
            child: Text('Mantener activa en segundo plano',
                style: TextStyle(fontSize: 17, fontWeight: FontWeight.bold)),
          ),
        ]),
        const SizedBox(height: 8),
        const Text(
            'Con el servidor encendido, MauriExplorerAr se mantiene activa '
            'con su notificación aunque salgas de la app. Para que Android '
            'no la duerma, permite también que no optimice su batería.',
            style: TextStyle(color: Colors.white70)),
        const SizedBox(height: 10),
        if (exempt == null)
          const Text('Comprobando la batería…',
              style: TextStyle(color: Colors.white70))
        else if (exempt)
          const Row(children: [
            Icon(Icons.check_circle, color: kFolder, size: 20),
            SizedBox(width: 8),
            Expanded(child: Text(
                'Permitido: Android no optimiza la batería de la app.')),
          ])
        else ...[
          const Text('Todavía no permitido: Android podría dormir la app '
              'y cortar el servidor.',
              style: TextStyle(color: kGold, fontWeight: FontWeight.w700)),
          const SizedBox(height: 10),
          FilledButton.icon(
            icon: const Icon(Icons.battery_saver),
            label: const Text('Mantener activa en segundo plano'),
            onPressed: () async {
              await KeepAlive.requestBatteryExemption();
              await _check();
            },
          ),
        ],
      ]),
    );
  }
}

/// Servidor explorable: otros dispositivos (navegador, móvil, TV) exploran
/// SOLO las carpetas que Mauricio comparta, con PIN opcional y permiso de
/// solo lectura o lectura/escritura. QR + dirección local, encender/apagar.
class ExploreServerScreen extends StatefulWidget {
  const ExploreServerScreen({super.key});
  @override
  State<ExploreServerScreen> createState() => _ExploreServerState();
}

class _ExploreServerState extends State<ExploreServerScreen> {
  final node = LocalNode.instance;
  final pinCtrl = TextEditingController();
  @override
  void initState() {
    super.initState();
    pinCtrl.text = node.explorePin;
    node.tick.addListener(_refresh);
  }
  void _refresh() { if (mounted) setState(() {}); }
  @override
  void dispose() {
    node.tick.removeListener(_refresh);
    pinCtrl.dispose();
    super.dispose();
  }
  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Servidor para explorar')),
      body: ListView(padding: const EdgeInsets.all(16), children: [
        const Text(
            'Desde el navegador de otro dispositivo en tu misma WiFi se '
            'podrán explorar solo las carpetas que compartas aquí. '
            'Con el interruptor encendido se mantiene activo aunque '
            'cierres la app, con su icono en la barra de notificaciones; '
            'se detiene solo al apagarlo aquí o con «Detener» en la '
            'notificación.',
            style: TextStyle(color: Colors.white70)),
        if (node.reactivated && node.running) ...[
          const SizedBox(height: 12),
          const Text(
              'El servidor se reactivó automáticamente (el sistema lo '
              'había detenido o el teléfono se reinició).',
              style: TextStyle(color: Colors.amber, fontWeight: FontWeight.w700)),
        ],
        if (node.lastError != null) ...[
          const SizedBox(height: 12),
          Text(node.lastError!,
              style: const TextStyle(color: kRed, fontWeight: FontWeight.w700)),
        ],
        const SizedBox(height: 16),
        Container(
          decoration: card3d(),
          padding: const EdgeInsets.all(16),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              const Icon(Icons.travel_explore, color: kFolder, size: 36),
              const SizedBox(width: 12),
              const Expanded(child: Text('Servidor explorable',
                  style: TextStyle(fontSize: 17, fontWeight: FontWeight.bold))),
              Switch(
                value: node.exploreEnabled,
                onChanged: (v) async {
                  await node.setService(explore: v);
                  _refresh();
                },
              ),
            ]),
            if (node.exploreEnabled && !node.running)
              const Text('Activado: arrancando el servidor…',
                  style: TextStyle(color: Colors.white70)),
            if (node.running) ...[
              Text(
                  node.activeExploreRequests == 1
                      ? 'Activo en segundo plano · 1 conexión ahora'
                      : 'Activo en segundo plano · ${node.activeExploreRequests} conexiones ahora',
                  style: const TextStyle(color: kFolder, fontWeight: FontWeight.w700)),
              const SizedBox(height: 6),
              SelectableText('Dirección: ${node.exploreUrl}',
                  style: const TextStyle(color: kCyan, fontWeight: FontWeight.w700)),
              const SizedBox(height: 10),
              CopyShareButtons(
                copyText: node.exploreUrl,
                shareText: 'Explora las carpetas compartidas de mi '
                    'MauriExplorerAr en esta dirección (misma WiFi): '
                    '${node.exploreUrl}',
              ),
              const SizedBox(height: 10),
              Center(child: Container(color: Colors.white,
                  padding: const EdgeInsets.all(10),
                  child: QrImageView(data: node.exploreUrl, size: 190))),
            ] else
              const Text('Apagado', style: TextStyle(color: Colors.white70)),
          ]),
        ),
        const SizedBox(height: 16),
        const BackgroundKeepAliveCard(),
        const SizedBox(height: 16),
        const Text('Carpetas que permites ver',
            style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
        if (node.sharedFolders.isEmpty)
          const Padding(padding: EdgeInsets.symmetric(vertical: 8),
              child: Text('Ninguna todavía: añade una carpeta para compartirla.',
                  style: TextStyle(color: Colors.white70))),
        for (final f in node.sharedFolders)
          ListTile(
            leading: const Icon(Icons.folder, color: kFolder),
            title: Text(_base(f)),
            subtitle: Text(f, style: const TextStyle(fontSize: 12)),
            trailing: IconButton(icon: const Icon(Icons.close),
                onPressed: () { node.sharedFolders.remove(f); node.saveExploreConfig(); node.tick.value++; }),
          ),
        FilledButton.icon(
          icon: const Icon(Icons.create_new_folder),
          label: const Text('Añadir carpeta compartida'),
          onPressed: () async {
            final f = await pickFolder(context, title: 'Carpeta a compartir');
            if (f != null && !node.sharedFolders.contains(f)) {
              node.sharedFolders.add(f);
              node.saveExploreConfig();
              node.tick.value++;
            }
          },
        ),
        const SizedBox(height: 16),
        SwitchListTile(
          title: const Text('Permitir escritura'),
          subtitle: Text(node.exploreWrite
              ? 'Pueden subir y borrar dentro de las carpetas compartidas'
              : 'Solo lectura: pueden ver y descargar, no modificar'),
          value: node.exploreWrite,
          onChanged: (v) { node.exploreWrite = v; node.saveExploreConfig(); node.tick.value++; },
        ),
        const SizedBox(height: 8),
        TextField(
          controller: pinCtrl,
          keyboardType: TextInputType.number,
          decoration: const InputDecoration(
            labelText: 'PIN de acceso (opcional)',
            hintText: 'Vacío = sin PIN',
            border: OutlineInputBorder(),
          ),
          onChanged: (v) { node.explorePin = v.trim(); node.saveExploreConfig(); },
        ),
        const SizedBox(height: 20),
        const Text('Por internet (fuera de tu WiFi)',
            style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
        const Text(
            'Con código de sala vía tu Cloudflare: directo entre '
            'dispositivos y relay TURN solo si la red bloquea el directo. '
            'Solo se exploran las carpetas compartidas de arriba.',
            style: TextStyle(color: Colors.white70)),
        const SizedBox(height: 10),
        FilledButton.icon(
          icon: const Icon(Icons.public),
          label: const Text('Compartir por internet (crear código)'),
          onPressed: () => Navigator.push(context, MaterialPageRoute(
              builder: (_) => const InternetExploreScreen(host: true))),
        ),
        const SizedBox(height: 10),
        OutlinedButton.icon(
          icon: const Icon(Icons.travel_explore),
          label: const Text('Explorar otro dispositivo por internet'),
          onPressed: () => Navigator.push(context, MaterialPageRoute(
              builder: (_) => const InternetExploreScreen(host: false))),
        ),
      ]),
    );
  }
}

/// Servidores locales: HTTP (vía LocalNode) y FTP simple.
class LocalServersScreen extends StatefulWidget {
  const LocalServersScreen({super.key});
  @override
  State<LocalServersScreen> createState() => _LocalServersState();
}

class _LocalServersState extends State<LocalServersScreen> {
  final node = LocalNode.instance;
  final ftp = _FtpServer.instance;
  String? ip;

  @override
  void initState() {
    super.initState();
    node.tick.addListener(_refresh);
    localIp().then((v) {
      if (mounted) setState(() => ip = v);
    });
  }

  void _refresh() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    node.tick.removeListener(_refresh);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Servidores locales')),
      body: ListView(padding: const EdgeInsets.all(16), children: [
        const Text(
            'Sirven archivos solo en tu red local (misma WiFi), sin cifrar. '
            'Apágalos cuando no los uses.',
            style: TextStyle(color: Colors.white70)),
        if (node.lastError != null || ftp.lastError != null) ...[
          const SizedBox(height: 12),
          Text(node.lastError ?? ftp.lastError!,
              style: const TextStyle(color: kRed, fontWeight: FontWeight.w700)),
        ],
        const SizedBox(height: 16),
        const BackgroundKeepAliveCard(),
        const SizedBox(height: 16),
        Container(
          decoration: card3d(),
          padding: const EdgeInsets.all(16),
          child:
              Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              const Icon(Icons.language, color: kCyan, size: 36),
              const SizedBox(width: 12),
              const Expanded(
                child: Text('Servidor HTTP',
                    style:
                        TextStyle(fontSize: 17, fontWeight: FontWeight.bold)),
              ),
              Switch(
                value: (node.uploadEnabled || node.downloadEnabled) && node.running,
                onChanged: (v) async {
                  try {
                    await node.setService(upload: v, download: v);
                  } catch (e) {
                    if (mounted) ScaffoldMessenger.of(context).showSnackBar(
                        SnackBar(content: Text('Servidor HTTP: $e')));
                  }
                  _refresh();
                },
              ),
            ]),
            if (node.running) ...[
              SelectableText('Dirección: ${node.url}',
                  style: const TextStyle(color: kCyan, fontWeight: FontWeight.w700)),
              const SizedBox(height: 10),
              CopyShareButtons(
                copyText: node.url,
                shareText: 'Sube o descarga archivos con mi MauriExplorerAr '
                    'en esta dirección (misma WiFi): ${node.url}',
              ),
              const SizedBox(height: 10),
              Center(
                child: Container(
                  color: Colors.white,
                  padding: const EdgeInsets.all(10),
                  child: QrImageView(data: node.url, size: 170),
                ),
              ),
              const SizedBox(height: 10),
              const Text(
                  'Desde el navegador de otro dispositivo se pueden subir '
                  'archivos a Descargas/MauriExplorerAr y descargar los '
                  'que compartas aquí:'),
              for (final p in node.sharedFiles)
                ListTile(
                  dense: true,
                  leading: const Icon(Icons.insert_drive_file, color: kCyan),
                  title: Text(_base(p),
                      maxLines: 1, overflow: TextOverflow.ellipsis),
                  trailing: IconButton(
                    icon: const Icon(Icons.close),
                    onPressed: () {
                      node.sharedFiles.remove(p);
                      node.tick.value++;
                    },
                  ),
                ),
              Wrap(spacing: 10, children: [
                FilledButton.icon(
                  icon: const Icon(Icons.add),
                  label: const Text('Compartir archivos'),
                  onPressed: () async {
                    final files = await pickFiles(context);
                    node.sharedFiles.addAll(files);
                    node.tick.value++;
                  },
                ),
                if (node.sharedFiles.isNotEmpty)
                  TextButton(
                    onPressed: () {
                      node.sharedFiles.clear();
                      node.tick.value++;
                    },
                    child: const Text('Dejar de compartir'),
                  ),
              ]),
            ],
          ]),
        ),
        const SizedBox(height: 16),
        Container(
          decoration: card3d(),
          padding: const EdgeInsets.all(16),
          child:
              Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              const Icon(Icons.folder_shared, color: kGold, size: 36),
              const SizedBox(width: 12),
              const Expanded(
                child: Text('Servidor FTP',
                    style:
                        TextStyle(fontSize: 17, fontWeight: FontWeight.bold)),
              ),
              Switch(
                value: ftp.running,
                onChanged: (v) async {
                  try {
                    if (v) { await ftp.start(); ip = await localIp(); } else { await ftp.stop(); }
                  } catch (e) {
                    if (mounted) ScaffoldMessenger.of(context).showSnackBar(
                        SnackBar(content: Text('Servidor FTP: $e')));
                  }
                  _refresh();
                },
              ),
            ]),
            if (ftp.running) ...[
              Text('Dirección: ftp://${ip ?? '?'}:${ftp.port}',
                  style: const TextStyle(color: kCyan)),
              Text('Usuario: ${ftp.user}   Clave: ${ftp.password}'),
              const Text(
                  'Sin acceso anónimo: solo con el usuario y la clave de '
                  'arriba. Raíz: almacenamiento interno. Solo modo '
                  'pasivo (PASV/EPSV).',
                  style: TextStyle(color: Colors.white70)),
              const SizedBox(height: 10),
              Center(
                child: Container(
                  color: Colors.white,
                  padding: const EdgeInsets.all(10),
                  child: QrImageView(
                      data: 'ftp://${ip ?? ''}:${ftp.port}', size: 170),
                ),
              ),
            ] else
              const Text('Apagado', style: TextStyle(color: Colors.white70)),
          ]),
        ),
      ]),
    );
  }
}

/// Servidor FTP mínimo (modo pasivo) con dart:io.
class _FtpServer {
  static final _FtpServer instance = _FtpServer._();
  _FtpServer._();
  ServerSocket? _server;
  final Set<Socket> _clients = {};
  final String root = kStorageRoot;
  final String user = 'mauri';
  String password = _randomId().substring(0, 6);
  int port = kFtpPort;
  bool get running => _server != null;
  String? lastError;

  Future<void> start() async {
    if (running) return;
    lastError = null;
    try {
      try {
        _server = await ServerSocket.bind(InternetAddress.anyIPv4, kFtpPort);
      } catch (_) {
        _server = await ServerSocket.bind(InternetAddress.anyIPv4, 0);
      }
    } catch (e) {
      lastError = 'No se pudo iniciar el servidor FTP: $e';
      return;
    }
    port = _server!.port;
    _server!.listen((socket) {
      _clients.add(socket);
      _handleClient(socket).whenComplete(() => _clients.remove(socket));
    }, onError: (_) {});
    await KeepAlive.acquire('ftp');
  }

  Future<void> stop() async {
    await _server?.close();
    _server = null;
    // Cerrar también las sesiones ya conectadas: antes seguían
    // operando tras apagar el servidor.
    for (final c in [..._clients]) {
      try {
        await c.close();
      } catch (_) {}
      c.destroy();
    }
    _clients.clear();
    await KeepAlive.release('ftp');
  }

  /// ¿[target] (ya resuelto por _resolve) sigue dentro de la raíz tras
  /// resolver enlaces simbólicos?
  Future<bool> _confined(String target) async {
    try {
      final realRoot = await Directory(root).resolveSymbolicLinks();
      var probe = target;
      while (await FileSystemEntity.type(probe) ==
              FileSystemEntityType.notFound &&
          probe != root) {
        probe = File(probe).parent.path;
      }
      final real = await Directory(probe).resolveSymbolicLinks();
      return real == realRoot || real.startsWith('$realRoot/');
    } catch (_) {
      return target == root || target.startsWith('$root/');
    }
  }

  String _resolve(String cwd, String arg) {
    var rel = arg.startsWith('/') ? arg : '$cwd/$arg';
    final parts = <String>[];
    for (final p in rel.split('/')) {
      if (p.isEmpty || p == '.') continue;
      if (p == '..') {
        if (parts.isNotEmpty) parts.removeLast();
      } else {
        parts.add(p);
      }
    }
    return parts.isEmpty ? root : '$root/${parts.join('/')}';
  }

  String _rel(String abs) => abs == root ? '/' : abs.substring(root.length);

  Future<void> _handleClient(Socket socket) async {
    var cwd = '/';
    var authed = false;
    var pendingUser = '';
    ServerSocket? pasv;
    void reply(String line) {
      try {
        socket.write('$line\r\n');
      } catch (_) {}
    }

    Future<Socket?> openData() async {
      if (pasv == null) return null;
      try {
        final data = await pasv!.first.timeout(const Duration(seconds: 20));
        await pasv!.close();
        pasv = null;
        return data;
      } catch (_) {
        return null;
      }
    }

    reply('220 MauriExplorerAr FTP listo');
    try {
      final lines = socket
          .cast<List<int>>()
          .transform(utf8.decoder)
          .transform(const LineSplitter());
      await for (final raw in lines) {
        final line = raw.trim();
        if (line.isEmpty) continue;
        final space = line.indexOf(' ');
        final cmd = (space < 0 ? line : line.substring(0, space)).toUpperCase();
        final arg = space < 0 ? '' : line.substring(space + 1).trim();
        if (!authed && cmd != 'USER' && cmd != 'PASS' && cmd != 'QUIT') {
          reply('530 Inicia sesión primero');
          continue;
        }
        if (authed &&
            const {'CWD', 'LIST', 'NLST', 'RETR', 'STOR', 'DELE', 'RMD', 'MKD', 'RNFR', 'RNTO', 'SIZE', 'MDTM'}
                .contains(cmd) &&
            arg.isNotEmpty &&
            !arg.startsWith('-')) {
          if (!await _confined(_resolve(cwd, arg))) {
            reply('550 Ruta no permitida');
            continue;
          }
        }
        switch (cmd) {
          case 'USER':
            pendingUser = arg;
            reply('331 Contraseña requerida');
            break;
          case 'PASS':
            // Sin acceso anónimo: antes cualquiera en la WiFi entraba
            // con lectura/escritura/borrado de todo el almacenamiento.
            if (pendingUser == user && arg == password) {
              authed = true;
              reply('230 Sesión iniciada');
            } else {
              reply('530 Usuario o clave incorrectos');
            }
            break;
          case 'QUIT':
            reply('221 Adiós');
            await socket.close();
            return;
          case 'SYST':
            reply('215 UNIX Type: L8');
            break;
          case 'FEAT':
            socket.write('211-Features:\r\n UTF8\r\n211 End\r\n');
            break;
          case 'OPTS':
            reply('200 OK');
            break;
          case 'NOOP':
            reply('200 OK');
            break;
          case 'TYPE':
          case 'MODE':
          case 'STRU':
            reply('200 OK');
            break;
          case 'PWD':
          case 'XPWD':
            reply('257 "$cwd"');
            break;
          case 'CWD':
            final target = _resolve(cwd, arg);
            if (await Directory(target).exists()) {
              cwd = _rel(target);
              reply('250 Carpeta cambiada a $cwd');
            } else {
              reply('550 Carpeta no encontrada');
            }
            break;
          case 'CDUP':
            cwd = _rel(File(_resolve(cwd, '')).parent.path.startsWith(root)
                ? File(_resolve(cwd, '')).parent.path
                : root);
            if (!cwd.startsWith('/')) cwd = '/$cwd';
            reply('250 Carpeta cambiada a $cwd');
            break;
          case 'PASV':
            await pasv?.close();
            pasv = await ServerSocket.bind(InternetAddress.anyIPv4, 0);
            final ip = await localIp() ?? '127.0.0.1';
            final nums = ip.split('.').join(',');
            reply('227 Entering Passive Mode '
                '($nums,${pasv!.port ~/ 256},${pasv!.port % 256})');
            break;
          case 'EPSV':
            await pasv?.close();
            pasv = await ServerSocket.bind(InternetAddress.anyIPv4, 0);
            reply('229 Entering Extended Passive Mode (|||${pasv!.port}|)');
            break;
          case 'LIST':
          case 'NLST':
            final target = arg.isEmpty || arg.startsWith('-')
                ? _resolve(cwd, '')
                : _resolve(cwd, arg);
            reply('150 Abriendo conexión de datos');
            final data = await openData();
            if (data == null) {
              reply('425 Sin conexión de datos');
              break;
            }
            try {
              const months = [
                'Jan',
                'Feb',
                'Mar',
                'Apr',
                'May',
                'Jun',
                'Jul',
                'Aug',
                'Sep',
                'Oct',
                'Nov',
                'Dec'
              ];
              final entities = await Directory(target).list().toList();
              entities.sort((a, b) => _base(a.path)
                  .toLowerCase()
                  .compareTo(_base(b.path).toLowerCase()));
              for (final e in entities) {
                final st = await e.stat();
                final isDir = e is Directory;
                final d = st.modified;
                final time =
                    '${d.hour.toString().padLeft(2, '0')}:${d.minute.toString().padLeft(2, '0')}';
                if (cmd == 'NLST') {
                  data.write('${_base(e.path)}\r\n');
                } else {
                  data.write(
                      '${isDir ? 'drwxr-xr-x' : '-rw-r--r--'} 1 owner group '
                      '${isDir ? 0 : st.size} ${months[d.month - 1]} '
                      '${d.day.toString().padLeft(2)} $time ${_base(e.path)}\r\n');
                }
              }
            } catch (_) {}
            await data.close();
            reply('226 Listado completo');
            break;
          case 'RETR':
            final target = _resolve(cwd, arg);
            final file = File(target);
            if (!await file.exists()) {
              reply('550 Archivo no encontrado');
              break;
            }
            reply('150 Enviando ${await file.length()} bytes');
            final data = await openData();
            if (data == null) {
              reply('425 Sin conexión de datos');
              break;
            }
            await data.addStream(file.openRead());
            await data.close();
            reply('226 Transferencia completa');
            break;
          case 'STOR':
            final target = _resolve(cwd, arg);
            reply('150 Listo para recibir');
            final data = await openData();
            if (data == null) {
              reply('425 Sin conexión de datos');
              break;
            }
            await File(target).parent.create(recursive: true);
            final sink = File(target).openWrite();
            await sink.addStream(data);
            await sink.close();
            await data.close();
            reply('226 Archivo guardado');
            break;
          case 'SIZE':
            final f = File(_resolve(cwd, arg));
            if (await f.exists()) {
              reply('213 ${await f.length()}');
            } else {
              reply('550 Archivo no encontrado');
            }
            break;
          case 'DELE':
            try {
              await File(_resolve(cwd, arg)).delete();
              reply('250 Eliminado');
            } catch (_) {
              reply('550 No se pudo eliminar');
            }
            break;
          case 'MKD':
            try {
              await Directory(_resolve(cwd, arg)).create(recursive: true);
              reply('257 Carpeta creada');
            } catch (_) {
              reply('550 No se pudo crear');
            }
            break;
          case 'RMD':
            try {
              await Directory(_resolve(cwd, arg)).delete();
              reply('250 Carpeta eliminada');
            } catch (_) {
              reply('550 No se pudo eliminar (¿vacía?)');
            }
            break;
          default:
            reply('502 Comando no implementado');
        }
      }
    } catch (_) {
      // Cliente desconectado.
    } finally {
      await pasv?.close();
      try {
        await socket.close();
      } catch (_) {}
    }
  }
}

class _RemoteEntry {
  final String name;
  final bool isDir;
  final int size;
  final String path;
  const _RemoteEntry(this.name, this.isDir, this.size, this.path);
}

/// Cliente FTP mínimo (modo pasivo) con dart:io.
class _FtpClient {
  Socket? _ctrl;
  final List<String> _lines = [];
  final List<Completer<String>> _waiters = [];
  String _buffer = '';

  Future<void> connect(String host, int port, String user, String pass) async {
    _ctrl =
        await Socket.connect(host, port, timeout: const Duration(seconds: 15));
    _ctrl!.cast<List<int>>().transform(utf8.decoder).listen((chunk) {
      _buffer += chunk;
      while (_buffer.contains('\n')) {
        final idx = _buffer.indexOf('\n');
        final line = _buffer.substring(0, idx).trim();
        _buffer = _buffer.substring(idx + 1);
        if (_waiters.isNotEmpty) {
          _waiters.removeAt(0).complete(line);
        } else {
          _lines.add(line);
        }
      }
    });
    await _readReply();
    await _command('USER $user');
    final r = await _command('PASS $pass');
    if (!r.startsWith('230')) throw Exception('Login rechazado: $r');
    await _command('TYPE I');
  }

  Future<String> _nextLine() {
    if (_lines.isNotEmpty) return Future.value(_lines.removeAt(0));
    final c = Completer<String>();
    _waiters.add(c);
    return c.future.timeout(const Duration(seconds: 30));
  }

  Future<String> _readReply() async {
    var line = await _nextLine();
    if (line.length > 3 && line[3] == '-') {
      final code = line.substring(0, 3);
      while (true) {
        line = await _nextLine();
        if (line.startsWith('$code ')) break;
      }
    }
    return line;
  }

  Future<String> _command(String cmd) async {
    _ctrl!.write('$cmd\r\n');
    return _readReply();
  }

  Future<Socket> _openData() async {
    final r = await _command('PASV');
    final m = RegExp(r'\((\d+),(\d+),(\d+),(\d+),(\d+),(\d+)\)').firstMatch(r);
    if (m == null) throw Exception('PASV rechazado: $r');
    final host = '${m.group(1)}.${m.group(2)}.${m.group(3)}.${m.group(4)}';
    final port = int.parse(m.group(5)!) * 256 + int.parse(m.group(6)!);
    return Socket.connect(host, port, timeout: const Duration(seconds: 15));
  }

  Future<List<_RemoteEntry>> list(String path) async {
    final data = await _openData();
    final collecting = data
        .cast<List<int>>()
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .toList();
    final r = await _command(path.isEmpty ? 'LIST' : 'LIST $path');
    if (!r.startsWith('150') && !r.startsWith('125')) {
      data.destroy();
      throw Exception('LIST rechazado: $r');
    }
    final lines = await collecting;
    await _readReply();
    final out = <_RemoteEntry>[];
    for (final line in lines) {
      if (line.trim().isEmpty) continue;
      final parts = line.trim().split(RegExp(r'\s+'));
      if (parts.length < 9) continue;
      final name = parts.sublist(8).join(' ');
      if (name == '.' || name == '..') continue;
      final isDir = line.startsWith('d');
      final size = int.tryParse(parts[4]) ?? 0;
      out.add(_RemoteEntry(name, isDir, size,
          path.endsWith('/') ? '$path$name' : '$path/$name'));
    }
    out.sort((a, b) {
      if (a.isDir != b.isDir) return a.isDir ? -1 : 1;
      return a.name.toLowerCase().compareTo(b.name.toLowerCase());
    });
    return out;
  }

  Future<void> download(String remotePath, String localPath,
      void Function(int done) onProgress, bool Function() isCancelled) async {
    final data = await _openData();
    final r = await _command('RETR $remotePath');
    if (!r.startsWith('150') && !r.startsWith('125')) {
      throw Exception('RETR rechazado: $r');
    }
    final part = '$localPath.part';
    final sink = File(part).openWrite();
    var done = 0;
    try {
      await for (final chunk in data) {
        if (isCancelled()) {
          data.destroy();
          throw Exception('cancelado');
        }
        sink.add(chunk);
        done += chunk.length;
        onProgress(done);
      }
      await sink.close();
      await _readReply();
      await File(part).rename(localPath);
    } catch (e) {
      try {
        await sink.close();
      } catch (_) {}
      try {
        await File(part).delete();
      } catch (_) {}
      try {
        await File(localPath).delete();
      } catch (_) {}
      rethrow;
    }
  }

  Future<void> upload(String localPath, String remoteName,
      void Function(int done) onProgress, bool Function() isCancelled) async {
    final data = await _openData();
    final r = await _command('STOR $remoteName');
    if (!r.startsWith('150') && !r.startsWith('125')) {
      throw Exception('STOR rechazado: $r');
    }
    var done = 0;
    await for (final chunk in File(localPath).openRead()) {
      if (isCancelled()) {
        data.destroy();
        throw Exception('cancelado');
      }
      data.add(chunk);
      done += chunk.length;
      onProgress(done);
    }
    await data.flush();
    await data.close();
    await _readReply();
  }

  Future<void> delete(String path, {bool isDir = false}) async {
    final r = await _command(isDir ? 'RMD $path' : 'DELE $path');
    if (!r.startsWith('250')) throw Exception(r);
  }

  Future<void> mkdir(String path) async {
    final r = await _command('MKD $path');
    if (!r.startsWith('257')) throw Exception(r);
  }

  Future<void> close() async {
    try {
      await _command('QUIT');
    } catch (_) {}
    _ctrl?.destroy();
    _ctrl = null;
  }
}

/// Cliente FTP: conectar, explorar, descargar, subir, eliminar.
class FtpClientScreen extends StatefulWidget {
  const FtpClientScreen({super.key});
  @override
  State<FtpClientScreen> createState() => _FtpClientState();
}

class _FtpClientState extends State<FtpClientScreen> {
  final hostCtrl = TextEditingController();
  final portCtrl = TextEditingController(text: '21');
  final userCtrl = TextEditingController(text: 'anonymous');
  final passCtrl = TextEditingController();
  _FtpClient? client;
  String path = '/';
  List<_RemoteEntry> entries = [];
  bool busy = false;
  String? status;

  @override
  void initState() {
    super.initState();
    Store.load().then((s) {
      final last = s['ftpLast'] as Map<String, dynamic>?;
      if (last != null && mounted) {
        setState(() {
          hostCtrl.text = (last['host'] ?? '') as String;
          portCtrl.text = '${last['port'] ?? 21}';
          userCtrl.text = (last['user'] ?? 'anonymous') as String;
        });
      }
    });
  }

  @override
  void dispose() {
    client?.close();
    super.dispose();
  }

  void _msg(String m) {
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(m)));
    }
  }

  Future<void> _connect() async {
    setState(() {
      busy = true;
      status = 'Conectando…';
    });
    try {
      await client?.close();
      client = _FtpClient();
      await client!.connect(
          hostCtrl.text.trim(),
          int.tryParse(portCtrl.text) ?? 21,
          userCtrl.text.trim(),
          passCtrl.text);
      path = '/';
      await _refresh();
      final store = await Store.load();
      store['ftpLast'] = {
        'host': hostCtrl.text.trim(),
        'port': int.tryParse(portCtrl.text) ?? 21,
        'user': userCtrl.text.trim(),
      };
      await Store.save(store);
      setState(() => status = 'Conectado a ${hostCtrl.text.trim()}');
    } catch (e) {
      client = null;
      setState(() => status = 'Error: $e');
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> _refresh() async {
    if (client == null) return;
    setState(() => busy = true);
    try {
      entries = await client!.list(path);
    } catch (e) {
      _msg('Error listando: $e');
      entries = [];
    }
    if (mounted) setState(() => busy = false);
  }

  Future<void> _download(_RemoteEntry e) async {
    final dest = await _uniqueDest(kDownloadsDir, e.name);
    final ok = await runWithProgress(context, title: 'Descargando ${e.name}',
        task: (onProgress, isCancelled) async {
      await client!.download(e.path, dest, (done) {
        onProgress(e.size > 0 ? done / e.size : 0,
            '${fmtSize(done)} de ${fmtSize(e.size)}');
      }, isCancelled);
    });
    if (ok) _msg('Guardado en Descargas/MauriExplorerAr/${e.name}');
  }

  Future<void> _upload() async {
    final files = await pickFiles(context);
    for (final f in files) {
      if (!mounted) return;
      final size = await File(f).length();
      final remote =
          path.endsWith('/') ? '$path${_base(f)}' : '$path/${_base(f)}';
      await runWithProgress(context, title: 'Subiendo ${_base(f)}',
          task: (onProgress, isCancelled) async {
        await client!.upload(f, remote, (done) {
          onProgress(size > 0 ? done / size : 0,
              '${fmtSize(done)} de ${fmtSize(size)}');
        }, isCancelled);
      });
    }
    try {
      await _refresh();
    } catch (_) {
      // _refresh ya avisó del error
    }
  }

  Future<void> _entryMenu(_RemoteEntry e) async {
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: kCard2,
      builder: (c) => SafeArea(
        child: Wrap(children: [
          if (!e.isDir)
            ListTile(
              leading: const Icon(Icons.download, color: kCyan),
              title: const Text('Descargar'),
              onTap: () {
                Navigator.pop(c);
                _download(e);
              },
            ),
          ListTile(
            leading: const Icon(Icons.delete, color: kGold),
            title: const Text('Eliminar del servidor'),
            onTap: () async {
              Navigator.pop(c);
              try {
                await client!.delete(e.path, isDir: e.isDir);
                await _refresh();
              } catch (err) {
                _msg('No se pudo eliminar: $err');
              }
            },
          ),
          ListTile(
            leading: const Icon(Icons.info, color: kGreen),
            title: const Text('Propiedades'),
            subtitle:
                Text('${e.path}\n${e.isDir ? 'Carpeta' : fmtSize(e.size)}'),
            onTap: () => Navigator.pop(c),
          ),
        ]),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Cliente FTP')),
      body: ListView(padding: const EdgeInsets.all(16), children: [
        TextField(
          controller: hostCtrl,
          decoration: const InputDecoration(
              labelText: 'Servidor (IP o nombre)',
              hintText: '192.168.1.50',
              border: OutlineInputBorder()),
          keyboardType: TextInputType.url,
        ),
        const SizedBox(height: 10),
        Row(children: [
          SizedBox(
            width: 110,
            child: TextField(
              controller: portCtrl,
              decoration: const InputDecoration(
                  labelText: 'Puerto', border: OutlineInputBorder()),
              keyboardType: TextInputType.number,
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: TextField(
              controller: userCtrl,
              decoration: const InputDecoration(
                  labelText: 'Usuario', border: OutlineInputBorder()),
            ),
          ),
        ]),
        const SizedBox(height: 10),
        TextField(
          controller: passCtrl,
          obscureText: true,
          decoration: const InputDecoration(
              labelText: 'Contraseña', border: OutlineInputBorder()),
        ),
        const SizedBox(height: 12),
        FilledButton.icon(
          icon: const Icon(Icons.link),
          label: const Text('Conectar'),
          onPressed: busy ? null : _connect,
        ),
        if (status != null) ...[
          const SizedBox(height: 10),
          Text(status!, style: const TextStyle(color: Colors.white70)),
        ],
        if (client != null) ...[
          const SizedBox(height: 16),
          Row(children: [
            Expanded(
                child: Text(path,
                    style: const TextStyle(color: kCyan),
                    overflow: TextOverflow.ellipsis)),
            if (path != '/')
              IconButton(
                icon: const Icon(Icons.arrow_upward),
                tooltip: 'Subir',
                onPressed: () {
                  final parts = path
                      .split('/')
                      .where((e) => e.isNotEmpty)
                      .toList()
                    ..removeLast();
                  path = parts.isEmpty ? '/' : '/${parts.join('/')}';
                  _refresh();
                },
              ),
            IconButton(
              icon: const Icon(Icons.upload),
              tooltip: 'Subir archivos aquí',
              onPressed: busy ? null : _upload,
            ),
            IconButton(
              icon: const Icon(Icons.create_new_folder),
              tooltip: 'Nueva carpeta',
              onPressed: () async {
                final ctrl = TextEditingController();
                final ok = await showDialog<bool>(
                  context: context,
                  builder: (c) => AlertDialog(
                    title: const Text('Nueva carpeta'),
                    content: TextField(controller: ctrl, autofocus: true),
                    actions: [
                      TextButton(
                          onPressed: () => Navigator.pop(c, false),
                          child: const Text('Cancelar')),
                      FilledButton(
                          onPressed: () => Navigator.pop(c, true),
                          child: const Text('Crear')),
                    ],
                  ),
                );
                if (ok == true && ctrl.text.trim().isNotEmpty) {
                  try {
                    await client!.mkdir(path.endsWith('/')
                        ? '$path${ctrl.text.trim()}'
                        : '$path/${ctrl.text.trim()}');
                    await _refresh();
                  } catch (e) {
                    _msg('No se pudo crear: $e');
                  }
                }
              },
            ),
          ]),
          if (busy) const LinearProgressIndicator(color: kCyan),
          for (final e in entries)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: FocusCard(
                onTap: () {
                  if (e.isDir) {
                    path = e.path;
                    _refresh();
                  } else {
                    _entryMenu(e);
                  }
                },
                onLong: () => _entryMenu(e),
                child: Row(children: [
                  Icon(e.isDir ? Icons.folder : Icons.insert_drive_file,
                      color: e.isDir ? kFolder : kCyan, size: 38),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(e.name,
                              maxLines: 1, overflow: TextOverflow.ellipsis),
                          Text(e.isDir ? 'Carpeta' : fmtSize(e.size),
                              style: const TextStyle(
                                  color: Colors.white70, fontSize: 12)),
                        ]),
                  ),
                  IconButton(
                    icon: const Icon(Icons.more_vert),
                    onPressed: () => _entryMenu(e),
                  ),
                ]),
              ),
            ),
        ],
      ]),
    );
  }
}

/// Cliente WebDAV mínimo con dart:io (PROPFIND/GET/PUT/DELETE/MKCOL,
/// autenticación Basic; Digest no soportado).
class _DavClient {
  final String base; // sin '/' final
  final String user;
  final String pass;
  _DavClient(this.base, this.user, this.pass);

  Map<String, String> get _auth => {
        if (user.isNotEmpty)
          'Authorization': 'Basic ${base64Encode(utf8.encode('$user:$pass'))}',
      };

  String _url(String path) {
    final encoded = path
        .split('/')
        .map((seg) => seg.isEmpty ? seg : Uri.encodeComponent(seg))
        .join('/');
    return '$base${encoded.startsWith('/') ? encoded : '/$encoded'}';
  }

  Future<List<_RemoteEntry>> list(String path) async {
    final client = HttpClient();
    try {
      final req = await client.openUrl('PROPFIND', Uri.parse(_url(path)));
      _auth.forEach(req.headers.set);
      req.headers.set('Depth', '1');
      req.headers.contentType = ContentType('application', 'xml');
      req.write('<?xml version="1.0"?><propfind xmlns="DAV:"><prop>'
          '<displayname/><getcontentlength/><resourcetype/>'
          '</prop></propfind>');
      final resp = await req.close();
      final body = await resp.transform(utf8.decoder).join();
      if (resp.statusCode != 207 && resp.statusCode != 200) {
        throw Exception('PROPFIND HTTP ${resp.statusCode}');
      }
      final out = <_RemoteEntry>[];
      final responseRe =
          RegExp(r'<[^>]*response[^>]*>(.*?)</[^>]*response>', dotAll: true);
      String? tag(String xml, String name) {
        final m = RegExp('<[^>]*$name[^>]*>(.*?)</[^>]*$name>', dotAll: true)
            .firstMatch(xml);
        return m?.group(1)?.trim();
      }

      final basePath = Uri.parse(base).path;
      for (final m in responseRe.allMatches(body)) {
        final xml = m.group(1)!;
        final hrefRaw = tag(xml, 'href');
        if (hrefRaw == null) continue;
        var href = Uri.decodeComponent(hrefRaw);
        // Quitar el prefijo de la base para trabajar con rutas relativas.
        if (basePath.isNotEmpty && href.startsWith(basePath)) {
          href = href.substring(basePath.length);
        }
        if (!href.startsWith('/')) href = '/$href';
        final isDir =
            RegExp(r'<[^>]*collection').hasMatch(xml) || href.endsWith('/');
        var name = tag(xml, 'displayname') ?? '';
        if (name.isEmpty) {
          name = href.split('/').where((e) => e.isNotEmpty).lastOrNull ?? '';
        }
        final cleanHref = href.length > 1 && href.endsWith('/')
            ? href.substring(0, href.length - 1)
            : href;
        final cleanPath = path.length > 1 && path.endsWith('/')
            ? path.substring(0, path.length - 1)
            : path;
        if (cleanHref == cleanPath || name.isEmpty)
          continue; // la propia carpeta
        final size = int.tryParse(tag(xml, 'getcontentlength') ?? '') ?? 0;
        out.add(_RemoteEntry(name, isDir, size, cleanHref));
      }
      out.sort((a, b) {
        if (a.isDir != b.isDir) return a.isDir ? -1 : 1;
        return a.name.toLowerCase().compareTo(b.name.toLowerCase());
      });
      return out;
    } finally {
      client.close(force: true);
    }
  }

  Future<void> download(
      String remotePath,
      String localPath,
      void Function(int done, int total) onProgress,
      bool Function() isCancelled) async {
    final client = HttpClient();
    try {
      final req = await client.getUrl(Uri.parse(_url(remotePath)));
      _auth.forEach(req.headers.set);
      final resp = await req.close();
      if (resp.statusCode != 200) {
        throw Exception('GET HTTP ${resp.statusCode}');
      }
      final part = '$localPath.part';
      final sink = File(part).openWrite();
      var done = 0;
      try {
        await for (final chunk in resp) {
          if (isCancelled()) {
            throw Exception('cancelado');
          }
          sink.add(chunk);
          done += chunk.length;
          onProgress(done, resp.contentLength);
        }
        await sink.close();
        await File(part).rename(localPath);
      } catch (e) {
        try {
          await sink.close();
        } catch (_) {}
        try {
          await File(part).delete();
        } catch (_) {}
        try {
          await File(localPath).delete();
        } catch (_) {}
        rethrow;
      }
    } finally {
      client.close(force: true);
    }
  }

  Future<void> upload(
      String localPath,
      String remotePath,
      void Function(int done, int total) onProgress,
      bool Function() isCancelled) async {
    final client = HttpClient();
    try {
      final total = await File(localPath).length();
      final req = await client.putUrl(Uri.parse(_url(remotePath)));
      _auth.forEach(req.headers.set);
      req.contentLength = total;
      var done = 0;
      await for (final chunk in File(localPath).openRead()) {
        if (isCancelled()) throw Exception('cancelado');
        req.add(chunk);
        done += chunk.length;
        onProgress(done, total);
      }
      final resp = await req.close();
      await resp.drain<void>();
      if (resp.statusCode < 200 || resp.statusCode >= 300) {
        throw Exception('PUT HTTP ${resp.statusCode}');
      }
    } finally {
      client.close(force: true);
    }
  }

  Future<void> delete(String path) async {
    final client = HttpClient();
    try {
      final req = await client.deleteUrl(Uri.parse(_url(path)));
      _auth.forEach(req.headers.set);
      final resp = await req.close();
      await resp.drain<void>();
      if (resp.statusCode < 200 || resp.statusCode >= 300) {
        throw Exception('DELETE HTTP ${resp.statusCode}');
      }
    } finally {
      client.close(force: true);
    }
  }

  Future<void> mkdir(String path) async {
    final client = HttpClient();
    try {
      final req = await client.openUrl('MKCOL', Uri.parse(_url(path)));
      _auth.forEach(req.headers.set);
      final resp = await req.close();
      await resp.drain<void>();
      if (resp.statusCode < 200 || resp.statusCode >= 300) {
        throw Exception('MKCOL HTTP ${resp.statusCode}');
      }
    } finally {
      client.close(force: true);
    }
  }
}

/// Cliente WebDAV: conectar, explorar, descargar, subir, eliminar.
class WebDavClientScreen extends StatefulWidget {
  const WebDavClientScreen({super.key});
  @override
  State<WebDavClientScreen> createState() => _WebDavState();
}

class _WebDavState extends State<WebDavClientScreen> {
  final urlCtrl = TextEditingController();
  final userCtrl = TextEditingController();
  final passCtrl = TextEditingController();
  _DavClient? client;
  String path = '/';
  List<_RemoteEntry> entries = [];
  bool busy = false;
  String? status;

  @override
  void initState() {
    super.initState();
    Store.load().then((s) {
      final last = s['davLast'] as Map<String, dynamic>?;
      if (last != null && mounted) {
        setState(() {
          urlCtrl.text = (last['url'] ?? '') as String;
          userCtrl.text = (last['user'] ?? '') as String;
        });
      }
    });
  }

  void _msg(String m) {
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(m)));
    }
  }

  Future<void> _connect() async {
    var url = urlCtrl.text.trim();
    if (url.isEmpty) return;
    if (!url.startsWith('http')) url = 'https://$url';
    while (url.endsWith('/')) {
      url = url.substring(0, url.length - 1);
    }
    setState(() {
      busy = true;
      status = 'Conectando…';
      client = _DavClient(url, userCtrl.text.trim(), passCtrl.text);
      path = '/';
    });
    try {
      await _refresh();
      final store = await Store.load();
      store['davLast'] = {'url': url, 'user': userCtrl.text.trim()};
      await Store.save(store);
      setState(() => status = 'Conectado a $url');
    } catch (e) {
      setState(() {
        status = 'Error: $e';
        client = null;
        entries = [];
      });
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> _refresh() async {
    if (client == null) return;
    setState(() => busy = true);
    try {
      entries = await client!.list(path);
    } catch (e) {
      _msg('Error listando: $e');
      entries = [];
      rethrow;
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> _download(_RemoteEntry e) async {
    final dest = await _uniqueDest(kDownloadsDir, e.name);
    final ok = await runWithProgress(context, title: 'Descargando ${e.name}',
        task: (onProgress, isCancelled) async {
      await client!.download(e.path, dest, (done, total) {
        onProgress(total > 0 ? done / total : 0,
            '${fmtSize(done)} de ${fmtSize(total)}');
      }, isCancelled);
    });
    if (ok) _msg('Guardado en Descargas/MauriExplorerAr/${e.name}');
  }

  Future<void> _upload() async {
    final files = await pickFiles(context);
    for (final f in files) {
      if (!mounted) return;
      final remote = '${path.endsWith('/') ? path : '$path/'}${_base(f)}';
      await runWithProgress(context, title: 'Subiendo ${_base(f)}',
          task: (onProgress, isCancelled) async {
        await client!.upload(f, remote, (done, total) {
          onProgress(total > 0 ? done / total : 0,
              '${fmtSize(done)} de ${fmtSize(total)}');
        }, isCancelled);
      });
    }
    try {
      await _refresh();
    } catch (_) {
      // _refresh ya avisó del error
    }
  }

  Future<void> _entryMenu(_RemoteEntry e) async {
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: kCard2,
      builder: (c) => SafeArea(
        child: Wrap(children: [
          if (!e.isDir)
            ListTile(
              leading: const Icon(Icons.download, color: kCyan),
              title: const Text('Descargar'),
              onTap: () {
                Navigator.pop(c);
                _download(e);
              },
            ),
          ListTile(
            leading: const Icon(Icons.delete, color: kGold),
            title: const Text('Eliminar del servidor'),
            onTap: () async {
              Navigator.pop(c);
              try {
                await client!.delete(e.path);
                await _refresh();
              } catch (err) {
                _msg('No se pudo eliminar: $err');
              }
            },
          ),
        ]),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Cliente WebDAV')),
      body: ListView(padding: const EdgeInsets.all(16), children: [
        TextField(
          controller: urlCtrl,
          decoration: const InputDecoration(
            labelText: 'URL WebDAV',
            hintText: 'https://tu-nube.com/remote.php/dav/files/usuario',
            border: OutlineInputBorder(),
          ),
          keyboardType: TextInputType.url,
        ),
        const SizedBox(height: 10),
        TextField(
          controller: userCtrl,
          decoration: const InputDecoration(
              labelText: 'Usuario', border: OutlineInputBorder()),
        ),
        const SizedBox(height: 10),
        TextField(
          controller: passCtrl,
          obscureText: true,
          decoration: const InputDecoration(
              labelText: 'Contraseña', border: OutlineInputBorder()),
        ),
        const SizedBox(height: 12),
        FilledButton.icon(
          icon: const Icon(Icons.link),
          label: const Text('Conectar'),
          onPressed: busy ? null : _connect,
        ),
        if (status != null) ...[
          const SizedBox(height: 10),
          Text(status!, style: const TextStyle(color: Colors.white70)),
        ],
        if (client != null) ...[
          const SizedBox(height: 16),
          Row(children: [
            Expanded(
                child: Text(path,
                    style: const TextStyle(color: kCyan),
                    overflow: TextOverflow.ellipsis)),
            if (path != '/')
              IconButton(
                icon: const Icon(Icons.arrow_upward),
                tooltip: 'Subir',
                onPressed: () {
                  final parts = path
                      .split('/')
                      .where((e) => e.isNotEmpty)
                      .toList()
                    ..removeLast();
                  path = parts.isEmpty ? '/' : '/${parts.join('/')}';
                  _refresh();
                },
              ),
            IconButton(
              icon: const Icon(Icons.upload),
              tooltip: 'Subir archivos aquí',
              onPressed: busy ? null : _upload,
            ),
          ]),
          if (busy) const LinearProgressIndicator(color: kCyan),
          for (final e in entries)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: FocusCard(
                onTap: () {
                  if (e.isDir) {
                    path = e.path;
                    _refresh();
                  } else {
                    _entryMenu(e);
                  }
                },
                onLong: () => _entryMenu(e),
                child: Row(children: [
                  Icon(e.isDir ? Icons.folder : Icons.insert_drive_file,
                      color: e.isDir ? kFolder : kCyan, size: 38),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(e.name,
                              maxLines: 1, overflow: TextOverflow.ellipsis),
                          Text(e.isDir ? 'Carpeta' : fmtSize(e.size),
                              style: const TextStyle(
                                  color: Colors.white70, fontSize: 12)),
                        ]),
                  ),
                  IconButton(
                    icon: const Icon(Icons.more_vert),
                    onPressed: () => _entryMenu(e),
                  ),
                ]),
              ),
            ),
        ],
      ]),
    );
  }
}

/// SFTP / SMB: pantalla de conexión con estado honesto.
/// No se incluye motor SFTP/SMB en esta versión para no arriesgar la
/// compilación con paquetes cuya API no está verificada en este
/// proyecto; los datos se guardan para cuando se active.
class SftpSmbScreen extends StatefulWidget {
  const SftpSmbScreen({super.key});
  @override
  State<SftpSmbScreen> createState() => _SftpSmbState();
}

class _SftpSmbState extends State<SftpSmbScreen> {
  String protocol = 'SFTP';
  final hostCtrl = TextEditingController();
  final portCtrl = TextEditingController(text: '22');
  final userCtrl = TextEditingController();
  final passCtrl = TextEditingController();
  final shareCtrl = TextEditingController();

  @override
  void initState() {
    super.initState();
    Store.load().then((s) {
      final last = s['sftpSmbLast'] as Map<String, dynamic>?;
      if (last != null && mounted) {
        setState(() {
          protocol = (last['protocol'] ?? 'SFTP') as String;
          hostCtrl.text = (last['host'] ?? '') as String;
          portCtrl.text = '${last['port'] ?? 22}';
          userCtrl.text = (last['user'] ?? '') as String;
          shareCtrl.text = (last['share'] ?? '') as String;
        });
      }
    });
  }

  Future<void> _save() async {
    if (hostCtrl.text.trim().isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('Escribe el servidor (IP o nombre) antes de guardar')));
      return;
    }
    final store = await Store.load();
    store['sftpSmbLast'] = {
      'protocol': protocol,
      'host': hostCtrl.text.trim(),
      'port': int.tryParse(portCtrl.text) ?? (protocol == 'SFTP' ? 22 : 445),
      'user': userCtrl.text.trim(),
      'share': shareCtrl.text.trim(),
    };
    await Store.save(store);
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Datos guardados en este dispositivo')));
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('SFTP / SMB')),
      body: ListView(padding: const EdgeInsets.all(16), children: [
        Container(
          decoration: card3d(),
          padding: const EdgeInsets.all(16),
          child: const Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(children: [
                  Icon(Icons.info, color: kGold),
                  SizedBox(width: 10),
                  Expanded(
                    child: Text('Estado honesto de esta versión',
                        style: TextStyle(
                            fontSize: 16, fontWeight: FontWeight.bold)),
                  ),
                ]),
                SizedBox(height: 10),
                Text('SFTP y SMB todavía no tienen motor dentro de '
                    'MauriExplorerAr: no se ha incluido ningún paquete '
                    'sin verificar su API en este proyecto, para no '
                    'romper la compilación de toda la app.\n\n'
                    'Puedes dejar guardados los datos de conexión aquí. '
                    'Mientras tanto, para mover archivos con ese mismo '
                    'equipo tienes funcionando: PasaArchivos (local e '
                    'internet), servidor/cliente FTP y cliente WebDAV.'),
              ]),
        ),
        const SizedBox(height: 16),
        SegmentedButton<String>(
          segments: const [
            ButtonSegment(value: 'SFTP', label: Text('SFTP')),
            ButtonSegment(value: 'SMB', label: Text('SMB')),
          ],
          selected: {protocol},
          onSelectionChanged: (s) => setState(() {
            protocol = s.first;
            portCtrl.text = protocol == 'SFTP' ? '22' : '445';
          }),
        ),
        const SizedBox(height: 14),
        TextField(
          controller: hostCtrl,
          decoration: const InputDecoration(
              labelText: 'Servidor (IP o nombre)',
              hintText: '192.168.1.50',
              border: OutlineInputBorder()),
          keyboardType: TextInputType.url,
        ),
        const SizedBox(height: 10),
        Row(children: [
          SizedBox(
            width: 110,
            child: TextField(
              controller: portCtrl,
              decoration: const InputDecoration(
                  labelText: 'Puerto', border: OutlineInputBorder()),
              keyboardType: TextInputType.number,
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: TextField(
              controller: userCtrl,
              decoration: const InputDecoration(
                  labelText: 'Usuario', border: OutlineInputBorder()),
            ),
          ),
        ]),
        const SizedBox(height: 10),
        TextField(
          controller: passCtrl,
          obscureText: true,
          decoration: const InputDecoration(
              labelText: 'Contraseña (no se guarda)',
              border: OutlineInputBorder()),
        ),
        if (protocol == 'SMB') ...[
          const SizedBox(height: 10),
          TextField(
            controller: shareCtrl,
            decoration: const InputDecoration(
                labelText: 'Recurso compartido',
                hintText: 'Documentos',
                border: OutlineInputBorder()),
          ),
        ],
        const SizedBox(height: 14),
        FilledButton.icon(
          icon: const Icon(Icons.save),
          label: const Text('Guardar datos de conexión'),
          onPressed: _save,
        ),
        const SizedBox(height: 10),
        const Text('Mientras tanto, con ese mismo equipo sí puedes:',
            style: TextStyle(fontWeight: FontWeight.w700)),
        const SizedBox(height: 10),
        FilledButton.icon(
          icon: const Icon(Icons.folder_shared),
          label: const Text('Abrir Cliente FTP'),
          onPressed: () => Navigator.push(context,
              MaterialPageRoute(builder: (_) => const FtpClientScreen())),
        ),
        const SizedBox(height: 10),
        FilledButton.icon(
          icon: const Icon(Icons.cloud),
          label: const Text('Abrir Cliente WebDAV'),
          onPressed: () => Navigator.push(context,
              MaterialPageRoute(builder: (_) => const WebDavClientScreen())),
        ),
        const SizedBox(height: 10),
        OutlinedButton.icon(
          icon: const Icon(Icons.wifi),
          label: const Text('Abrir PasaArchivos · Red local'),
          onPressed: () => Navigator.push(context,
              MaterialPageRoute(builder: (_) => const LocalPasaScreen())),
        ),
      ]),
    );
  }
}

/// Explorar por INTERNET las carpetas compartidas: sala con código en el
/// Worker Cloudflare de PasaArchivos (solo señalización), datos directos
/// por WebRTC y relay TURN solo si la red bloquea el directo. El anfitrión
/// solo expone LocalNode.sharedFolders; nada fuera de lo elegido.
class InternetExploreScreen extends StatefulWidget {
  final bool host;
  const InternetExploreScreen({super.key, required this.host});
  @override
  State<InternetExploreScreen> createState() => _InternetExploreState();
}

class _InternetExploreState extends State<InternetExploreScreen> {
  final node = LocalNode.instance;
  String workerUrl = kDefaultWorkerUrl;
  String? code;
  String status = 'Sin conectar.';
  String route = '';
  bool connected = false;
  bool pinOk = false;
  final codeCtrl = TextEditingController();
  final pinCtrl = TextEditingController();
  WebSocket? _ws;
  RTCPeerConnection? _pc;
  RTCDataChannel? _dc;
  Timer? _ping;
  bool _remoteSet = false;
  final List<RTCIceCandidate> _pendingIce = [];
  // Invitado: navegación remota
  int rootIdx = -1;
  String rel = '';
  List<Map<String, dynamic>> entries = [];
  bool remoteWrite = false;
  // Transferencia de archivo (descarga del invitado / subida si escritura)
  IOSink? _sink;
  String? _recvDestPath;
  String? _recvName;
  int _recvTotal = 0, _recvDone = 0;
  Completer<void>? _readyWait;
  int _acked = 0;
  String? _putDir; // anfitrión: carpeta destino de la subida entrante

  @override
  void initState() {
    super.initState();
    KeepAlive.acquire('explorar-internet');
    _init();
  }

  Future<void> _init() async {
    // Esperar la URL guardada antes de crear la sala: antes el
    // anfitrión creaba la sala en el Worker por defecto y el invitado
    // entraba en otro servidor.
    try {
      final s = await Store.load();
      final u = s['pasaWorkerUrl'] as String?;
      if (u != null && u.isNotEmpty && mounted) {
        setState(() => workerUrl = u);
      }
    } catch (_) {}
    if (widget.host && mounted) _createRoom();
  }

  @override
  void dispose() {
    KeepAlive.release('explorar-internet');
    _ping?.cancel();
    _sink?.close();
    if (_recvDestPath != null) {
      try {
        File('${_recvDestPath!}.part').deleteSync();
      } catch (_) {}
      try {
        File(_recvDestPath!).deleteSync();
      } catch (_) {}
    }
    _dc?.close();
    _pc?.close();
    _ws?.close();
    codeCtrl.dispose();
    pinCtrl.dispose();
    super.dispose();
  }

  void _st(String s) { if (mounted) setState(() => status = s); }

  Future<Map<String, dynamic>> _httpJson(String method, String path) async {
    final client = HttpClient();
    try {
      final req = method == 'POST'
          ? await client.postUrl(Uri.parse('$workerUrl$path'))
          : await client.getUrl(Uri.parse('$workerUrl$path'));
      final resp = await req.close();
      final body = await resp.transform(utf8.decoder).join();
      if (resp.statusCode != HttpStatus.ok) throw Exception('HTTP ${resp.statusCode}');
      return jsonDecode(body) as Map<String, dynamic>;
    } finally {
      client.close(force: true);
    }
  }

  Future<void> _createRoom() async {
    try {
      final res = await _httpJson('POST', '/api/rooms');
      await _join((res['code'] as String).toUpperCase());
    } catch (e) {
      _st('No se pudo crear la sala: $e');
    }
  }

  Future<void> _join(String room) async {
    room = room.trim().toUpperCase();
    if (room.length < 4) { _st('Escribe el código.'); return; }
    // Cerrar la conexión anterior antes de reconectar (p. ej. tras un
    // PIN incorrecto): antes quedaban dos WebSockets y un PC viejo.
    _ping?.cancel();
    try { await _dc?.close(); } catch (_) {}
    try { await _pc?.close(); } catch (_) {}
    try { await _ws?.close(); } catch (_) {}
    _dc = null;
    _pc = null;
    _ws = null;
    _remoteSet = false;
    _pendingIce.clear();
    connected = false;
    pinOk = false;
    setState(() => code = room);
    if (widget.host) {
      // v2.0.19: el código también se ve en la notificación del
      // servidor persistente.
      LocalNode.instance.internetCode = room;
      LocalNode.instance._pushNotification(force: true);
    }
    _st(widget.host
        ? 'Sala $room creada. Comparte el código o el QR; esperando al otro dispositivo…'
        : 'Entrando en la sala $room…');
    try {
      final wsBase = workerUrl.replaceFirst('https://', 'wss://').replaceFirst('http://', 'ws://');
      _ws = await WebSocket.connect('$wsBase/api/rooms/$room/ws?cid=${_randomId()}');
      _ws!.listen(_onSignal, onError: (Object e) => _st('Señalización: $e'));
      _ping = Timer.periodic(const Duration(seconds: 25), (_) {
        try { _ws?.add(jsonEncode({'type': 'ping'})); } catch (_) {}
      });
    } catch (e) {
      _st('No se pudo entrar: $e');
    }
  }

  void _signal(Map<String, dynamic> m) {
    try { _ws?.add(jsonEncode(m)); } catch (_) {}
  }

  Future<RTCPeerConnection> _ensurePc() async {
    if (_pc != null) return _pc!;
    List<dynamic> ice = [
      {'urls': ['stun:stun.cloudflare.com:3478', 'stun:stun.l.google.com:19302']}
    ];
    try {
      final res = await _httpJson('GET', '/api/ice');
      if (res['iceServers'] is List) ice = res['iceServers'] as List;
    } catch (_) {}
    final pc = await createPeerConnection({'iceServers': ice, 'sdpSemantics': 'unified-plan'});
    pc.onIceCandidate = (c) {
      if (c.candidate == null || c.candidate!.isEmpty) return;
      _signal({'type': 'ice', 'candidate': {'candidate': c.candidate, 'sdpMid': c.sdpMid, 'sdpMLineIndex': c.sdpMLineIndex}});
    };
    pc.onDataChannel = _setup;
    pc.onConnectionState = (s) {
      if (s == RTCPeerConnectionState.RTCPeerConnectionStateFailed) {
        _st('La conexión falló: la red bloquea el directo y el relay no respondió. Prueba en la misma WiFi.');
      }
    };
    _pc = pc;
    return pc;
  }

  Future<void> _detectRoute() async {
    try {
      final stats = await _pc!.getStats();
      var relay = false;
      for (final r in stats) {
        final v = r.values;
        if ('${v['candidateType']}' == 'relay') relay = true;
      }
      route = relay
          ? 'Ruta: relay TURN de tu Cloudflare (la red bloqueaba el directo)'
          : 'Ruta: directa entre dispositivos';
    } catch (_) {
      route = 'Ruta: WebRTC (directa o relay según la red)';
    }
    if (mounted) setState(() {});
  }

  void _setup(RTCDataChannel ch) {
    _dc = ch;
    ch.onDataChannelState = (s) {
      final open = s == RTCDataChannelState.RTCDataChannelOpen;
      if (mounted) setState(() => connected = open);
      if (open) {
        _detectRoute();
        if (widget.host) {
          _st('¡Conectados! El otro dispositivo ya puede explorar tus carpetas compartidas.');
        } else {
          _st('¡Conectados!');
          _send({'t': 'explore-pin', 'pin': pinCtrl.text.trim()});
        }
      }
    };
    ch.onMessage = _onMsg;
  }

  Future<void> _onSignal(dynamic data) async {
    Map<String, dynamic> msg;
    try { msg = jsonDecode(data as String) as Map<String, dynamic>; } catch (_) { return; }
    switch (msg['type']) {
      case 'peer-joined':
        if (connected) return;
        final pc = await _ensurePc();
        final ch = await pc.createDataChannel('explorar', RTCDataChannelInit()..ordered = true);
        _setup(ch);
        final offer = await pc.createOffer();
        await pc.setLocalDescription(offer);
        _signal({'type': 'offer', 'sdp': {'type': offer.type, 'sdp': offer.sdp}});
        break;
      case 'offer':
        final pc = await _ensurePc();
        final sdp = msg['sdp'] as Map<String, dynamic>;
        await pc.setRemoteDescription(RTCSessionDescription(sdp['sdp'] as String?, sdp['type'] as String?));
        _remoteSet = true;
        await _flushIce();
        final answer = await pc.createAnswer();
        await pc.setLocalDescription(answer);
        _signal({'type': 'answer', 'sdp': {'type': answer.type, 'sdp': answer.sdp}});
        break;
      case 'answer':
        final pc = await _ensurePc();
        final sdp = msg['sdp'] as Map<String, dynamic>;
        await pc.setRemoteDescription(RTCSessionDescription(sdp['sdp'] as String?, sdp['type'] as String?));
        _remoteSet = true;
        await _flushIce();
        break;
      case 'ice':
        final c = msg['candidate'] as Map<String, dynamic>?;
        if (c == null) return;
        final cand = RTCIceCandidate(c['candidate'] as String?, c['sdpMid'] as String?, (c['sdpMLineIndex'] as num?)?.toInt());
        if (_pc == null || !_remoteSet) { _pendingIce.add(cand); }
        else { try { await _pc!.addCandidate(cand); } catch (_) {} }
        break;
      case 'peer-left':
        if (!connected) _st('El otro dispositivo ha salido.');
        break;
    }
  }

  Future<void> _flushIce() async {
    for (final c in _pendingIce) {
      try { await _pc!.addCandidate(c); } catch (_) {}
    }
    _pendingIce.clear();
  }

  void _send(Map<String, dynamic> m) {
    try { _dc?.send(RTCDataChannelMessage(jsonEncode(m))); } catch (_) {}
  }

  String? _confined(int idx, String relPath) {
    if (idx < 0 || idx >= node.sharedFolders.length) return null;
    if (relPath.split('/').contains('..')) return null;
    final root = node.sharedFolders[idx];
    final target = relPath.isEmpty ? root : '$root/$relPath';
    return (target == root || target.startsWith('$root/')) ? target : null;
  }

  /// _confined + resolución de enlaces simbólicos.
  Future<String?> _confinedReal(int idx, String relPath) async {
    final target = _confined(idx, relPath);
    if (target == null) return null;
    try {
      final root = node.sharedFolders[idx];
      final realRoot = await Directory(root).resolveSymbolicLinks();
      var probe = target;
      while (await FileSystemEntity.type(probe) ==
              FileSystemEntityType.notFound &&
          probe != root) {
        probe = File(probe).parent.path;
      }
      final real = await Directory(probe).resolveSymbolicLinks();
      return (real == realRoot || real.startsWith('$realRoot/'))
          ? target
          : null;
    } catch (_) {
      return target;
    }
  }

  Future<void> _hostList(int idx, String relPath) async {
    if (idx < 0) {
      _send({'t': 'explore-entries', 'write': node.exploreWrite, 'entries': [
        for (var i = 0; i < node.sharedFolders.length; i++)
          {'name': _base(node.sharedFolders[i]), 'dir': true, 'root': i, 'size': 0}
      ]});
      return;
    }
    final target = await _confinedReal(idx, relPath);
    if (target == null) { _send({'t': 'explore-error', 'msg': 'Ruta no permitida'}); return; }
    final out = <Map<String, dynamic>>[];
    try {
      await for (final e in Directory(target).list(followLinks: false)) {
        final name = _base(e.path);
        if (name.startsWith('.')) continue;
        var size = 0;
        if (e is File) { try { size = await e.length(); } catch (_) {} }
        out.add({'name': name, 'dir': e is Directory, 'size': size});
      }
    } catch (e) {
      _send({'t': 'explore-error', 'msg': '$e'});
      return;
    }
    out.sort((a, b) {
      if (a['dir'] != b['dir']) return a['dir'] == true ? -1 : 1;
      return '${a['name']}'.toLowerCase().compareTo('${b['name']}'.toLowerCase());
    });
    _send({'t': 'explore-entries', 'write': node.exploreWrite, 'entries': out});
  }

  Future<void> _sendFile(String path) async {
    final file = File(path);
    final total = await file.length();
    _acked = 0;
    _readyWait = Completer<void>();
    _send({'t': 'file-meta', 'name': _base(path), 'size': total});
    try {
      await _readyWait!.future.timeout(const Duration(seconds: 60));
      final raf = await file.open();
      var sent = 0;
      while (sent < total) {
        while (sent - _acked > 4 * 1024 * 1024 && connected) {
          await Future<void>.delayed(const Duration(milliseconds: 30));
        }
        if (!connected) break;
        final n = min(64 * 1024, total - sent);
        final buf = Uint8List(n);
        final read = await raf.readInto(buf);
        if (read <= 0) break;
        _dc!.send(RTCDataChannelMessage.fromBinary(read == n ? buf : Uint8List.sublistView(buf, 0, read)));
        sent += read;
      }
      await raf.close();
      _send({'t': 'file-done'});
    } catch (e) {
      _send({'t': 'explore-error', 'msg': 'No se pudo enviar el archivo: $e'});
      _st('Error enviando: $e');
    }
  }

  Future<void> _onMsg(RTCDataChannelMessage message) async {
    if (message.isBinary) {
      _sink?.add(message.binary);
      _recvDone += message.binary.length;
      if (_recvDone - _acked > 512 * 1024 || _recvDone >= _recvTotal) {
        _acked = _recvDone;
        _send({'t': 'ack', 'received': _recvDone});
      }
      if (mounted) setState(() {});
      return;
    }
    Map<String, dynamic> msg;
    try { msg = jsonDecode(message.text) as Map<String, dynamic>; } catch (_) { return; }
    switch (msg['t']) {
      case 'explore-pin': // anfitrión valida
        pinOk = node.explorePin.isEmpty || '${msg['pin'] ?? ''}' == node.explorePin;
        _send({'t': 'explore-pin-result', 'ok': pinOk});
        if (pinOk) await _hostList(-1, '');
        break;
      case 'explore-pin-result':
        if (msg['ok'] == true) { _st('PIN correcto. Explorando…'); }
        else { _st('PIN incorrecto. Escríbelo y vuelve a conectar.'); }
        break;
      case 'explore-list':
        if (!pinOk) return;
        await _hostList((msg['root'] as num?)?.toInt() ?? -1, '${msg['rel'] ?? ''}');
        break;
      case 'explore-entries':
        setState(() {
          remoteWrite = msg['write'] == true;
          entries = (msg['entries'] as List? ?? []).map((e) => Map<String, dynamic>.from(e as Map)).toList();
        });
        break;
      case 'explore-error':
        _st('Error: ${msg['msg']}');
        break;
      case 'explore-get':
        if (!pinOk) return;
        final target = await _confinedReal((msg['root'] as num?)?.toInt() ?? -1, '${msg['rel'] ?? ''}');
        if (target != null && await File(target).exists()) {
          await _sendFile(target);
        } else {
          _send({'t': 'explore-error', 'msg': 'Archivo no encontrado'});
        }
        break;
      case 'explore-delete':
        if (!pinOk || !node.exploreWrite) return;
        final target = await _confinedReal((msg['root'] as num?)?.toInt() ?? -1, '${msg['rel'] ?? ''}');
        if (target != null && '${msg['rel']}'.isNotEmpty) {
          try { await deleteEntity(target); } catch (_) {}
          await _hostList((msg['root'] as num).toInt(), '${msg['parent'] ?? ''}');
        }
        break;
      case 'explore-put':
        if (!pinOk || !node.exploreWrite) return;
        _putDir = await _confinedReal((msg['root'] as num?)?.toInt() ?? -1, '${msg['rel'] ?? ''}');
        break;
      case 'file-meta':
        _recvName = _base('${msg['name'] ?? 'archivo'}');
        _recvTotal = (msg['size'] as num?)?.toInt() ?? 0;
        _recvDone = 0;
        _acked = 0;
        final dir = widget.host && _putDir != null ? _putDir! : kDownloadsDir;
        _recvDestPath = await _uniqueDest(dir, _recvName!);
        _sink = File('${_recvDestPath!}.part').openWrite();
        _st('Recibiendo $_recvName…');
        _send({'t': 'ready'});
        break;
      case 'ready':
        if (_readyWait != null && !_readyWait!.isCompleted) _readyWait!.complete();
        break;
      case 'ack':
        final r = (msg['received'] as num?)?.toInt() ?? 0;
        if (r > _acked) _acked = r;
        break;
      case 'file-done':
        await _sink?.flush();
        await _sink?.close();
        _sink = null;
        _putDir = null;
        if (_recvDestPath != null) {
          final part = File('${_recvDestPath!}.part');
          final got = await part.exists() ? await part.length() : 0;
          if (got == _recvTotal) {
            await part.rename(_recvDestPath!);
            _st(widget.host
                ? 'Archivo recibido en la carpeta compartida.'
                : 'Descargado $_recvName en Descargas/MauriExplorerAr');
          } else {
            try {
              await part.delete();
            } catch (_) {}
            try {
              await File(_recvDestPath!).delete();
            } catch (_) {}
            _st('Archivo incompleto: llegaron ${fmtSize(got)} de '
                '${fmtSize(_recvTotal)}. Inténtalo de nuevo.');
          }
          _recvDestPath = null;
        }
        if (!widget.host) _send({'t': 'explore-list', 'root': rootIdx, 'rel': rel});
        break;
    }
  }

  void _guestOpen(Map<String, dynamic> e) {
    if (rootIdx < 0) {
      setState(() { rootIdx = (e['root'] as num).toInt(); rel = ''; });
      _send({'t': 'explore-list', 'root': rootIdx, 'rel': ''});
      return;
    }
    final childRel = rel.isEmpty ? '${e['name']}' : '$rel/${e['name']}';
    if (e['dir'] == true) {
      setState(() => rel = childRel);
      _send({'t': 'explore-list', 'root': rootIdx, 'rel': childRel});
    } else {
      _send({'t': 'explore-get', 'root': rootIdx, 'rel': childRel});
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text(widget.host ? 'Compartir por internet' : 'Explorar por internet')),
      body: ListView(padding: const EdgeInsets.all(16), children: [
        Text(status, style: const TextStyle(fontWeight: FontWeight.w700)),
        if (route.isNotEmpty) Text(route, style: const TextStyle(color: kCyan)),
        const SizedBox(height: 12),
        if (widget.host) ...[
          if (code != null) ...[
            Text('Código: $code', style: const TextStyle(fontSize: 30, fontWeight: FontWeight.w900, color: kCyan)),
            const SizedBox(height: 10),
            Center(child: Container(color: Colors.white, padding: const EdgeInsets.all(10),
                child: QrImageView(data: code!, size: 180))),
            const Center(child: Text('El QR contiene solo el código de la sala',
                style: TextStyle(color: Colors.white70, fontSize: 12))),
            const SizedBox(height: 10),
            CopyShareButtons(
              copyText: code!,
              copiedMessage: 'Código copiado',
              shareText: 'Explora las carpetas compartidas de mi '
                  'MauriExplorerAr por internet: abre Red > Servidor para '
                  'explorar > Explorar otro dispositivo por internet y '
                  'mete este código: $code',
            ),
            const SizedBox(height: 10),
          ],
          Text(node.sharedFolders.isEmpty
              ? 'Ojo: no tienes carpetas compartidas; el otro dispositivo no verá nada. Añádelas en «Servidor para explorar».'
              : 'Solo se podrán explorar estas carpetas: ${node.sharedFolders.map(_base).join(', ')}'
                  '${node.exploreWrite ? ' (con escritura)' : ' (solo lectura)'}'
                  '${node.explorePin.isEmpty ? '' : ' · con PIN'}'),
        ] else ...[
          TextField(controller: codeCtrl, textCapitalization: TextCapitalization.characters,
              decoration: const InputDecoration(labelText: 'Código de la sala', border: OutlineInputBorder())),
          const SizedBox(height: 10),
          TextField(controller: pinCtrl, keyboardType: TextInputType.number,
              decoration: const InputDecoration(labelText: 'PIN (si el anfitrión puso uno)', border: OutlineInputBorder())),
          const SizedBox(height: 10),
          FilledButton.icon(icon: const Icon(Icons.login), label: const Text('Conectar'),
              onPressed: () => _join(codeCtrl.text)),
          if (connected && rootIdx >= 0)
            TextButton.icon(icon: const Icon(Icons.arrow_upward), label: const Text('Subir'),
                onPressed: () {
                  if (rel.isEmpty) {
                    setState(() => rootIdx = -1);
                    _send({'t': 'explore-list', 'root': -1, 'rel': ''});
                  } else {
                    final parent = rel.contains('/') ? rel.substring(0, rel.lastIndexOf('/')) : '';
                    setState(() => rel = parent);
                    _send({'t': 'explore-list', 'root': rootIdx, 'rel': parent});
                  }
                }),
          for (final e in entries)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: FocusCard(
                onTap: () => _guestOpen(e),
                child: Row(children: [
                  Icon(
                      e['dir'] == true
                          ? Icons.folder
                          : Icons.insert_drive_file,
                      color: e['dir'] == true ? kFolder : kCyan,
                      size: 36),
                  const SizedBox(width: 12),
                  Expanded(
                      child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                        Text('${e['name']}',
                            maxLines: 1, overflow: TextOverflow.ellipsis),
                        Text(
                            e['dir'] == true
                                ? 'Carpeta'
                                : fmtSize((e['size'] as num?)?.toInt() ?? 0),
                            style: const TextStyle(
                                color: Colors.white70, fontSize: 12)),
                      ])),
                  if (remoteWrite && rootIdx >= 0)
                    IconButton(
                        icon: const Icon(Icons.delete),
                        onPressed: () {
                          final childRel = rel.isEmpty
                              ? '${e['name']}'
                              : '$rel/${e['name']}';
                          _send({
                            't': 'explore-delete',
                            'root': rootIdx,
                            'rel': childRel,
                            'parent': rel
                          });
                        }),
                ]),
              ),
            ),
          if (connected && remoteWrite && rootIdx >= 0)
            FilledButton.icon(icon: const Icon(Icons.upload), label: const Text('Subir archivo aquí'),
                onPressed: () async {
                  final files = await pickFiles(context);
                  for (final f in files) {
                    _send({'t': 'explore-put', 'root': rootIdx, 'rel': rel});
                    await _sendFile(f);
                  }
                }),
        ],
      ]),
    );
  }
}
