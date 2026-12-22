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
import '../data/poll_signaling.dart';
import '../data/services.dart';
import '../domain/models.dart';
import 'archives.dart';
import 'theme.dart';
import 'whatsapp_watch.dart';

const int kDiscoveryPort = 48123;
const int kLocalHttpPort = 48124;
const int kFtpPort = 48125;
const String kDefaultWorkerUrl =
    'https://pasa-archivos.mauricio-pasaarchivos.workers.dev';

/// v2.0.21 — rotación automática de rutas de señalización.
/// Las operadoras españolas bloquean por IP rangos de Cloudflare
/// en ventana de partido (2026-12-13): si una ruta no responde
/// en 4 s, se prueba la siguiente sola. Cada espejo Pages sirve
/// la web de PasaArchivos con proxy de la API al mismo Worker y
/// resuelve a IPs distintas; la sala es la misma entre por
/// donde entre.
///
/// v2.0.23 — ruta principal pasa.jerezflix.com por sondeo HTTPS
/// (hosting ServerByt de Mauricio; ver poll_signaling.dart):
/// fuera de los rangos de Cloudflare que bloquean las
/// operadoras. Las rutas de Cloudflare quedan de reserva por
/// WebSocket, como siempre.
enum RouteKind { poll, ws }

class PasaRoute {
  final String label;
  final String base;
  final RouteKind kind;
  const PasaRoute(this.label, this.base, this.kind);

  /// «jerezflix (sondeo)» para la principal; las de Cloudflare
  /// conservan su nombre de siempre.
  String get displayLabel =>
      kind == RouteKind.poll ? '$label (sondeo)' : label;
}

class PasaRoutes {
  static const routes = <PasaRoute>[
    PasaRoute('jerezflix', 'https://pasa.jerezflix.com', RouteKind.poll),
    PasaRoute('pasa-archivos', 'https://pasa-archivos.pages.dev', RouteKind.ws),
    PasaRoute('mauri-archivos', 'https://mauri-archivos.pages.dev', RouteKind.ws),
    PasaRoute('pasaarchivos-mauri', 'https://pasaarchivos-mauri.pages.dev', RouteKind.ws),
    PasaRoute('mauri-pasaarchivos', 'https://mauri-pasaarchivos.pages.dev', RouteKind.ws),
    PasaRoute('workers.dev', kDefaultWorkerUrl, RouteKind.ws),
  ];

  static PasaRoute? routeFor(String base) {
    for (final r in routes) {
      if (r.base == base) return r;
    }
    return null;
  }

  static String labelFor(String base) {
    final r = routeFor(base);
    if (r != null) return r.label;
    final host = Uri.tryParse(base)?.host ?? base;
    return host.split('.').first;
  }

  static String displayLabelFor(String base) =>
      routeFor(base)?.displayLabel ?? labelFor(base);

  /// Una base suelta (recordada o personalizada) como ruta: el
  /// tipo sale de la lista conocida; un servidor personalizado
  /// desconocido se trata como WebSocket, como hasta ahora.
  static PasaRoute asRoute(String base) =>
      routeFor(base) ?? PasaRoute(labelFor(base), base, RouteKind.ws);

  /// Interpreta lo que pega el invitado: un código suelto o un
  /// enlace compartido («https://pasa.jerezflix.com/explorar.html#c=ABC123»,
  /// «https://…/#ABC123»). Devuelve el código y, si el enlace
  /// trae ruta, esa ruta para probarla primero.
  static ({String code, PasaRoute? route}) parseSharedInput(String input) {
    final text = input.trim();
    final uri = Uri.tryParse(text);
    if (uri != null &&
        (uri.scheme == 'https' || uri.scheme == 'http') &&
        uri.host.isNotEmpty) {
      var frag = uri.fragment;
      if (frag.startsWith('c=')) frag = frag.substring(2);
      frag = frag.split('&').first.trim().toUpperCase();
      final base = '${uri.scheme}://${uri.host}'
          '${uri.hasPort ? ':${uri.port}' : ''}';
      return (code: frag, route: asRoute(base));
    }
    return (code: text.toUpperCase(), route: null);
  }

  /// Orden de intento: ruta del enlace compartido (si la hay),
  /// servidor personalizado (si Mauricio escribió uno distinto),
  /// última ruta buena recordada y las rutas conocidas en orden
  /// (jerezflix primero). Sin repetidas.
  static Future<List<PasaRoute>> candidates(String preferred,
      {PasaRoute? first}) async {
    final out = <PasaRoute>[];
    void add(String? b) {
      if (b == null) return;
      var v = b.trim();
      while (v.endsWith('/')) {
        v = v.substring(0, v.length - 1);
      }
      if (v.isNotEmpty && !out.any((r) => r.base == v)) out.add(asRoute(v));
    }

    if (first != null) add(first.base);
    if (!routes.any((r) => r.base == preferred)) add(preferred);
    try {
      final s = await Store.load();
      add(s['pasaRoute'] as String?);
    } catch (_) {}
    for (final r in routes) {
      add(r.base);
    }
    return out;
  }

  static Future<void> remember(String base) async {
    try {
      await Store.update((s) => s['pasaRoute'] = base);
    } catch (_) {}
  }

  /// ¿Responde esta ruta? GET /api/health con timeout corto.
  static Future<bool> probe(String base) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 4);
    try {
      final req = await client
          .getUrl(Uri.parse('$base/api/health'))
          .timeout(const Duration(seconds: 4));
      final resp = await req.close().timeout(const Duration(seconds: 4));
      await resp.drain<void>();
      return resp.statusCode == HttpStatus.ok;
    } catch (_) {
      return false;
    } finally {
      client.close(force: true);
    }
  }

  static Future<Map<String, dynamic>> httpJson(
      String base, String method, String path) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 4);
    try {
      final uri = Uri.parse('$base$path');
      final req = method == 'POST'
          ? await client.postUrl(uri).timeout(const Duration(seconds: 4))
          : await client.getUrl(uri).timeout(const Duration(seconds: 4));
      final resp = await req.close().timeout(const Duration(seconds: 4));
      final body =
          await resp.transform(utf8.decoder).join().timeout(const Duration(seconds: 4));
      if (resp.statusCode != HttpStatus.ok) {
        throw Exception('HTTP ${resp.statusCode}');
      }
      return jsonDecode(body) as Map<String, dynamic>;
    } finally {
      client.close(force: true);
    }
  }

  /// Primera ruta viva según la sonda; null si ninguna responde.
  static Future<PasaRoute?> pickLive(String preferred,
      {void Function(PasaRoute skipped)? onSkip}) async {
    for (final route in await candidates(preferred)) {
      if (await probe(route.base)) return route;
      onSkip?.call(route);
    }
    return null;
  }
}

/// v2.0.23: abre la señalización de una ruta según su tipo:
/// sondeo HTTPS en jerezflix, WebSocket en Cloudflare. Ambos
/// entregan los mismos mensajes ya parseados.
Future<SignalingTransport> _connectRoute(
    PasaRoute route, String code, String cid, String role) async {
  if (route.kind == RouteKind.poll) {
    final poll =
        PollSignaling(base: route.base, code: code, cid: cid, role: role);
    await poll.connect();
    return poll;
  }
  final wsBase = route.base
      .replaceFirst('https://', 'wss://')
      .replaceFirst('http://', 'ws://');
  return WsSignaling.connect(
      '$wsBase/api/rooms/$code/ws?cid=$cid&role=$role', cid);
}

/// v2.0.23: el invitado escanea rutas hasta encontrar al
/// anfitrión: se une como guest y, si en 6 s no hay anfitrión en
/// esa ruta, sale (leave) y prueba la siguiente. Los mensajes
/// recibidos durante el escaneo se entregan en orden al
/// confirmar la ruta, sin perder la oferta.
Future<SignalingTransport?> _joinScanningAsGuest({
  required List<PasaRoute> routes,
  required String code,
  required String cid,
  required void Function(Map<String, dynamic>) onMessage,
  required void Function(Object) onError,
  void Function(PasaRoute trying)? onTrying,
  void Function(PasaRoute skipped)? onSkip,
}) async {
  for (final route in routes) {
    onTrying?.call(route);
    if (!await PasaRoutes.probe(route.base)) {
      onSkip?.call(route);
      continue;
    }
    SignalingTransport transport;
    try {
      transport = await _connectRoute(route, code, cid, 'guest');
    } catch (_) {
      onSkip?.call(route);
      continue;
    }
    final pending = <Map<String, dynamic>>[];
    var live = false;
    var hostSeen = false;
    final decided = Completer<bool>();
    final sub = transport.messages.listen(
      (m) {
        if (live) {
          onMessage(m);
          return;
        }
        pending.add(m);
        if (signalShowsHost(m)) {
          hostSeen = true;
          if (!decided.isCompleted) decided.complete(true);
        }
      },
      onError: (Object e) {
        if (!decided.isCompleted) {
          decided.complete(false);
        } else {
          onError(e);
        }
      },
      onDone: () {
        if (!decided.isCompleted) decided.complete(hostSeen);
      },
    );
    final found = await decided.future
        .timeout(const Duration(seconds: 6), onTimeout: () => hostSeen);
    if (found) {
      live = true;
      for (final m in pending) {
        onMessage(m);
      }
      pending.clear();
      return transport;
    }
    await sub.cancel();
    await transport.close();
    onSkip?.call(route);
  }
  return null;
}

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

/// v2.0.24 — selección de interfaz LAN para la red local.
///
/// Causa raíz del fallo «Red local no envía nada» (captura de
/// Mauricio, 2026-12-14 08:36): localIp() devolvía la primera IP
/// privada en orden de enumeración, y un 10.x de datos móviles
/// (CGNAT, p. ej. 10.41.202.177 con 5G activo) ganaba a la IP WiFi
/// 192.168.x. La app anunciaba esa IP inalcanzable desde la LAN,
/// el QR apuntaba a ella y el broadcast de descubrimiento salía
/// por la ruta por defecto (datos móviles), así que no aparecía
/// ningún dispositivo cercano.
///
/// Ahora cada candidata se puntúa por tipo de interfaz y clase de
/// IP: WiFi/Ethernet con IPv4 privada de LAN primero; datos
/// móviles y VPN quedan fuera como candidatas LAN.
class LanCandidate {
  final String iface; // nombre de interfaz (wlan0, rmnet0…)
  final String ip;
  final int score;
  const LanCandidate(this.iface, this.ip, this.score);

  /// ¿Sirve para anunciar la red local (alcanzable desde la LAN)?
  bool get lanUsable => score > 0;

  String get label {
    final kind = ifaceKindLabel(iface);
    return '$kind · $ip';
  }
}

String ifaceKindLabel(String iface) {
  final n = iface.toLowerCase();
  if (n.startsWith('wlan') || n.startsWith('wifi') || n.startsWith('swlan')) {
    return 'WiFi';
  }
  if (n.startsWith('ap') || n.contains('softap')) return 'Punto de acceso';
  if (n.startsWith('eth') || n.startsWith('en')) return 'Ethernet';
  if (_isCellularIface(n)) return 'Datos móviles';
  if (_isVpnIface(n)) return 'VPN';
  return iface;
}

bool _isCellularIface(String n) =>
    n.startsWith('rmnet') ||
    n.startsWith('ccmni') ||
    n.startsWith('v4-rmnet') ||
    n.startsWith('pdp') ||
    n.startsWith('wwan') ||
    n.startsWith('cell') ||
    n.startsWith('seth') ||
    n.contains('rmnet');

bool _isVpnIface(String n) =>
    n.startsWith('tun') ||
    n.startsWith('tap') ||
    n.startsWith('ppp') ||
    n.startsWith('wg') ||
    n.startsWith('ipsec');

bool _isWifiIface(String n) =>
    n.startsWith('wlan') ||
    n.startsWith('wifi') ||
    n.startsWith('swlan') ||
    n.startsWith('ap') ||
    n.contains('softap');

bool _isEthIface(String n) => n.startsWith('eth') || n.startsWith('en');

/// Puntúa una (interfaz, IP). >0 = candidata LAN utilizable.
/// Función pura: se prueba con interfaces simuladas en
/// test/lan_pick_test.dart.
int lanScore(String iface, String ip) {
  final n = iface.toLowerCase();
  final parts = ip.split('.').map(int.tryParse).toList();
  if (parts.length != 4 || parts.any((p) => p == null)) return -1000;
  final a = parts[0]!, b = parts[1]!;
  if (a == 127) return -1000; // loopback
  if (a == 169 && b == 254) return -900; // link-local sin DHCP
  final is192 = a == 192 && b == 168;
  final is172 = a == 172 && b >= 16 && b <= 31;
  final is10 = a == 10;
  final isPrivate = is192 || is172 || is10;
  if (_isCellularIface(n)) return -800; // datos móviles: nunca LAN
  if (_isVpnIface(n)) return -700; // VPN: no es la LAN física
  var score = 0;
  if (_isWifiIface(n)) {
    score += 100;
  } else if (_isEthIface(n)) {
    score += 90;
  } else if (n.startsWith('br') || n.startsWith('bridge')) {
    score += 40;
  } else {
    score += 30; // interfaz desconocida: posible, con cautela
  }
  if (is192) {
    score += 50;
  } else if (is172) {
    score += 40;
  } else if (is10) {
    // 10.x en WiFi/Ethernet = hotspot o LAN válida; en interfaz
    // desconocida puede ser CGNAT disfrazado: penaliza.
    score += (_isWifiIface(n) || _isEthIface(n)) ? 20 : -60;
  } else {
    score -= 50; // IP pública en interfaz local: no es LAN típica
  }
  if (!isPrivate) score -= 30;
  return score;
}

/// Ordena candidatas LAN de mejor a peor. Función pura.
List<LanCandidate> rankLanCandidates(List<(String, String)> ifaces) {
  final out = <LanCandidate>[];
  for (final (iface, ip) in ifaces) {
    out.add(LanCandidate(iface, ip, lanScore(iface, ip)));
  }
  out.sort((x, y) => y.score.compareTo(x.score));
  return out;
}

/// Candidatas LAN reales del dispositivo, ordenadas.
Future<List<LanCandidate>> lanCandidates() async {
  try {
    final ifs = await NetworkInterface.list(
        type: InternetAddressType.IPv4, includeLoopback: false);
    final pairs = <(String, String)>[
      for (final ni in ifs)
        for (final a in ni.addresses) (ni.name, a.address),
    ];
    return rankLanCandidates(pairs);
  } catch (_) {
    return const [];
  }
}

/// Mejor IP LAN (WiFi/Ethernet), o null si no hay red local
/// utilizable (p. ej. solo datos móviles). Antes devolvía
/// cualquier IP privada, incluida la de datos móviles.
Future<String?> localIp() async {
  final cands = await lanCandidates();
  for (final c in cands) {
    if (c.lanUsable) return c.ip;
  }
  return null;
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
      (
        Icons.chat,
        kGreen,
        'Vigilar descargas de WhatsApp',
        'Al descargar un archivo de un chat, te pregunto dónde guardarlo',
        () => const WhatsAppWatchScreen()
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
  Timer? _netWatch;
  String? ip;
  // v2.0.24: interfaz LAN elegida (WiFi/Ethernet) y candidatas.
  String? lanIface;
  List<LanCandidate> lanOptions = [];
  String? _manualIface; // elección manual de Mauricio, si la hace
  bool get lanAvailable => ip != null;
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
  int internetGuests = 0; // v2.0.22: invitados por internet conectados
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
      if (internetCode.isNotEmpty)
        '$internetGuests invitado(s) por internet',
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

  /// v2.0.24: (re)elige la interfaz LAN. Si la IP/interfaz cambia
  /// (WiFi reconectada, otra red), actualiza dirección y QR,
  /// reenlaza el descubrimiento a la interfaz nueva, limpia los
  /// pares de la subred anterior y anuncia al momento.
  Future<void> _refreshLan({bool initial = false}) async {
    lanOptions = await lanCandidates();
    LanCandidate? chosen;
    if (_manualIface != null) {
      for (final c in lanOptions) {
        if (c.iface == _manualIface && c.lanUsable) {
          chosen = c;
          break;
        }
      }
    }
    chosen ??= lanOptions.where((c) => c.lanUsable).firstOrNull;
    final newIp = chosen?.ip;
    final newIface = chosen?.iface;
    final changed = newIp != ip || newIface != lanIface;
    ip = newIp;
    lanIface = newIface;
    if (!initial && changed && running) {
      peers.clear();
      await _bindDiscovery();
      _announce();
    }
    if (changed) _notify();
  }

  /// Elección manual de interfaz desde la pantalla de red local.
  Future<void> setLanIface(String? iface) async {
    _manualIface = iface;
    await _refreshLan();
    if (running) {
      peers.clear();
      await _bindDiscovery();
      _announce();
    }
    _notify();
  }

  /// Enlaza el socket de descubrimiento a la IP LAN elegida: así
  /// el broadcast sale por la WiFi aunque la ruta por defecto sea
  /// datos móviles (con 5G activo, un socket genérico enviaba el
  /// descubrimiento por datos y no llegaba a la LAN).
  Future<void> _bindDiscovery() async {
    _udp?.close();
    _udp = null;
    discoveryError = null;
    try {
      final bindAddr = ip != null
          ? InternetAddress(ip!)
          : InternetAddress.anyIPv4;
      _udp = await RawDatagramSocket.bind(bindAddr, kDiscoveryPort,
          reuseAddress: true, reusePort: true);
      _udp!.broadcastEnabled = true;
      _udp!.listen(_onDatagram);
    } catch (e) {
      // Reserva: socket genérico (mejor que nada).
      try {
        _udp = await RawDatagramSocket.bind(
            InternetAddress.anyIPv4, kDiscoveryPort,
            reuseAddress: true, reusePort: true);
        _udp!.broadcastEnabled = true;
        _udp!.listen(_onDatagram);
      } catch (_) {
        _udp = null;
        discoveryError = 'Descubrimiento automático no disponible: usa la '
            'dirección manual o el QR. ($e)';
      }
    }
  }

  /// Texto real del estado de descubrimiento para la pantalla.
  String get discoveryStatus {
    if (discoveryError != null) return discoveryError!;
    if (!lanAvailable) {
      return 'Sin conexión WiFi: la red local necesita que este '
          'dispositivo esté en la misma WiFi que el otro. '
          'Conéctate a una WiFi y volverá a buscar solo.';
    }
    if (peers.isEmpty) {
      return 'Buscando en ${ifaceKindLabel(lanIface ?? '')} '
          '(${_subnetLabel(ip!)})… abre MauriExplorerAr (Red local) '
          'en el otro dispositivo, conectado a la misma WiFi.';
    }
    return '${peers.length} dispositivo(s) en la misma WiFi.';
  }

  String _subnetLabel(String ip) {
    final p = ip.split('.');
    return p.length == 4 ? '${p[0]}.${p[1]}.${p[2]}.x' : ip;
  }

  Future<void> _startImpl() async {
    await _loadConfig();
    lastError = null;
    try {
      await _refreshLan(initial: true);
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
    await KeepAlive.acquireMulticastLock();
    await _bindDiscovery();
    _announce();
    _announceTimer =
        Timer.periodic(const Duration(seconds: 3), (_) => _announce());
    // v2.0.24: vigila cambios de red (WiFi nueva, IP nueva) y
    // re-escanea sin reiniciar la pantalla.
    _netWatch?.cancel();
    _netWatch = Timer.periodic(
        const Duration(seconds: 5), (_) => _refreshLan());
    // v2.0.5: servicio en primer plano para que Android no mate el servidor.
    await KeepAlive.acquire('local');
    _pushNotification(force: true);
    _notify();
  }

  Future<void> stop() async {
    _announceTimer?.cancel();
    _netWatch?.cancel();
    _udp?.close();
    _udp = null;
    await KeepAlive.releaseMulticastLock();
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
      // Broadcast dirigido a la subred /24 de cada candidata LAN,
      // por si el router filtra el global.
      final seen = <String>{};
      for (final c in lanOptions.where((c) => c.lanUsable)) {
        final parts = c.ip.split('.');
        if (parts.length != 4) continue;
        final bcast = '${parts[0]}.${parts[1]}.${parts[2]}.255';
        if (!seen.add(bcast)) continue;
        _udp!.send(msg, InternetAddress(bcast), kDiscoveryPort);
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
      resp.write(_exploreRootPage());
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
      await _exploreFile(req, target);
      return;
    }
    if (type != FileSystemEntityType.directory) {
      resp.statusCode = HttpStatus.notFound;
      resp.write('No encontrado');
      await resp.close();
      return;
    }
    resp.write(await _exploreDirPage(seg[1], rel, target));
    await resp.close();
  }

  // ---- Galería web del servidor explorable (v2.0.20) ----
  // Vista previa con miniaturas para saber qué vídeo o imagen se
  // descarga antes de bajarlo: cuadrícula/lista, visor de imágenes,
  // reproductor de vídeo/audio con streaming por rangos, PDF en el
  // navegador, buscador y ordenación. Todo pasa por el mismo
  // confinamiento y PIN de _serveExplore.

  static const _thumbKinds = {'image', 'video', 'audio', 'pdf', 'doc', 'apk'};

  String _kindFor(String name, bool isDir) {
    if (isDir) return 'folder';
    final ext = name.contains('.') ? name.split('.').last.toLowerCase() : '';
    if (imageExts.contains(ext)) return 'image';
    if (videoExts.contains(ext)) return 'video';
    if (audioExts.contains(ext)) return 'audio';
    if (ext == 'pdf') return 'pdf';
    if (ext == 'apk') return 'apk';
    if (const {'doc','docx','xls','xlsx','ppt','pptx','odt','ods','odp','epub','txt','md','rtf'}.contains(ext)) return 'doc';
    if (const {'zip','rar','7z','tar','gz','xz','bz2'}.contains(ext)) return 'zip';
    return 'file';
  }

  ContentType _viewContentType(String name) {
    final ext = name.contains('.') ? name.split('.').last.toLowerCase() : '';
    switch (ext) {
      case 'jpg': case 'jpeg': return ContentType('image', 'jpeg');
      case 'png': return ContentType('image', 'png');
      case 'gif': return ContentType('image', 'gif');
      case 'webp': return ContentType('image', 'webp');
      case 'bmp': return ContentType('image', 'bmp');
      case 'svg': return ContentType('image', 'svg+xml');
      case 'mp4': case 'm4v': return ContentType('video', 'mp4');
      case 'webm': return ContentType('video', 'webm');
      case 'mov': return ContentType('video', 'quicktime');
      case 'mkv': return ContentType('video', 'x-matroska');
      case 'avi': return ContentType('video', 'x-msvideo');
      case '3gp': return ContentType('video', '3gpp');
      case 'ts': return ContentType('video', 'mp2t');
      case 'mp3': return ContentType('audio', 'mpeg');
      case 'm4a': return ContentType('audio', 'mp4');
      case 'ogg': case 'opus': return ContentType('audio', 'ogg');
      case 'wav': return ContentType('audio', 'wav');
      case 'flac': return ContentType('audio', 'flac');
      case 'aac': return ContentType('audio', 'aac');
      case 'pdf': return ContentType('application', 'pdf');
      case 'txt': case 'md': case 'log': return ContentType.text;
      // HTML y demás texto se sirven como texto plano: un archivo
      // compartido nunca debe ejecutar scripts en este origen.
      default: return ContentType.text;
    }
  }

  /// Sirve un archivo del servidor explorable según el modo:
  /// ?thumb=1 miniatura JPEG, ?info=1 JSON con duración, ?view=1
  /// en línea (visor/streaming) y sin parámetros descarga adjunta.
  Future<void> _exploreFile(HttpRequest req, String target) async {
    final resp = req.response;
    final file = File(target);
    final stat = await file.stat();
    final len = stat.size;
    final etag = '"$len-${stat.modified.millisecondsSinceEpoch}"';
    final q = req.uri.queryParameters;
    if (q['thumb'] == '1') {
      if (req.headers.value('if-none-match') == etag) {
        resp.statusCode = HttpStatus.notModified;
        await resp.close();
        return;
      }
      Uint8List? bytes;
      try {
        bytes = await Native.thumbnail(target);
      } catch (_) {}
      if (bytes == null || bytes.isEmpty) {
        resp.statusCode = HttpStatus.notFound;
        await resp.close();
        return;
      }
      resp.headers.contentType = ContentType('image', 'jpeg');
      resp.headers.set('Cache-Control', 'private, max-age=86400');
      resp.headers.set('ETag', etag);
      resp.contentLength = bytes.length;
      resp.add(bytes);
      await resp.close();
      return;
    }
    if (q['info'] == '1') {
      var dur = -1;
      try {
        dur = await Native.mediaDuration(target);
      } catch (_) {}
      resp.headers.contentType = ContentType.json;
      resp.headers.set('Cache-Control', 'private, max-age=3600');
      resp.write(jsonEncode({'dur': dur, 'size': len}));
      await resp.close();
      return;
    }
    final view = q['view'] == '1';
    if (view) {
      resp.headers.contentType = _viewContentType(_base(target));
      resp.headers.set('Content-Disposition',
          'inline; filename="${_base(target)}"');
      // Un archivo compartido no debe poder ejecutar scripts en el
      // origen del servidor (SVG/HTML): sandbox + nosniff.
      resp.headers.set('Content-Security-Policy', 'sandbox');
      resp.headers.set('X-Content-Type-Options', 'nosniff');
      resp.headers.set('Cache-Control', 'private, max-age=3600');
      resp.headers.set('ETag', etag);
    } else {
      resp.headers.contentType = ContentType.binary;
      resp.headers.set('Content-Disposition',
          'attachment; filename="${_base(target)}"');
    }
    resp.headers.set('Accept-Ranges', 'bytes');
    // Range: reanudar descargas y reproducir vídeo/audio en streaming.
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
  }

  String _fmtDur(int ms) {
    if (ms <= 0) return '';
    final s = ms ~/ 1000;
    final h = s ~/ 3600, m = (s % 3600) ~/ 60, ss = s % 60;
    final mm = h > 0 ? m.toString().padLeft(2, '0') : '$m';
    return '${h > 0 ? '$h:' : ''}$mm:${ss.toString().padLeft(2, '0')}';
  }

  String _fmtDate(DateTime d) {
    String two(int n) => n.toString().padLeft(2, '0');
    return '${two(d.day)}/${two(d.month)}/${d.year} ${two(d.hour)}:${two(d.minute)}';
  }

  /// Icono SVG por tipo (reserva cuando no hay miniatura).
  String _kindIcon(String kind) {
    const paths = {
      'folder': 'M3 5a2 2 0 012-2h4l2 2h8a2 2 0 012 2v10a2 2 0 01-2 2H5a2 2 0 01-2-2z',
      'image': 'M4 5h16a1 1 0 011 1v12a1 1 0 01-1 1H4a1 1 0 01-1-1V6a1 1 0 011-1zm4 3a2 2 0 100 4 2 2 0 000-4zm-3 9l4.5-4.5 3 3L17 11l3 3v3z',
      'video': 'M4 5h16a1 1 0 011 1v12a1 1 0 01-1 1H4a1 1 0 01-1-1V6a1 1 0 011-1zm6 4v6l5-3z',
      'audio': 'M9 18V6l10-2v11.5a3.5 3.5 0 11-2-3.16V6.6L11 8v10.5A3.5 3.5 0 119 18z',
      'pdf': 'M6 2h8l5 5v13a2 2 0 01-2 2H6a2 2 0 01-2-2V4a2 2 0 012-2zm7 1v4h4z',
      'doc': 'M6 2h8l5 5v13a2 2 0 01-2 2H6a2 2 0 01-2-2V4a2 2 0 012-2zm7 1v4h4zM8 12h8v2H8zm0 4h8v2H8z',
      'apk': 'M7 4h10a2 2 0 012 2v12a2 2 0 01-2 2H7a2 2 0 01-2-2V6a2 2 0 012-2zm3 6v4h4v-4z',
      'zip': 'M6 2h12a2 2 0 012 2v16a2 2 0 01-2 2H6a2 2 0 01-2-2V4a2 2 0 012-2zm5 0h2v4h-2zm0 6h2v3h-2zm0 5h2v3h-2z',
      'file': 'M6 2h8l5 5v13a2 2 0 01-2 2H6a2 2 0 01-2-2V4a2 2 0 012-2zm7 1v4h4z',
    };
    final p = paths[kind] ?? paths['file']!;
    return '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="$p"/></svg>';
  }

  static const _exploreCss = '''
:root{--bg:#04101F;--card:#0A2138;--card2:#0D2A47;--cyan:#19C2FF;--lime:#7FA845;--txt:#EAF6FF;--mut:#9FB8CC;--line:#14507E}
*{box-sizing:border-box}body{font-family:system-ui,-apple-system,'Segoe UI',sans-serif;background:radial-gradient(1200px 600px at 80% -10%,#0B3054 0,var(--bg) 55%);color:var(--txt);margin:0;padding:20px 16px 40px}
header{max-width:1100px;margin:0 auto}
h1{font-size:24px;margin:4px 0}.sub{color:var(--mut);font-size:13px}
.badge{display:inline-block;background:var(--card2);border:1px solid var(--line);border-radius:999px;padding:2px 10px;font-size:12px;color:var(--cyan)}
.crumbs{margin:14px 0 4px;font-size:15px}.crumbs a{color:var(--cyan);text-decoration:none}.crumbs span{color:var(--mut)}
.bar{display:flex;flex-wrap:wrap;gap:8px;align-items:center;margin:12px 0;max-width:1100px;margin-left:auto;margin-right:auto}
.bar input[type=search]{flex:1 1 200px;background:var(--card);border:1px solid var(--line);color:var(--txt);border-radius:12px;padding:10px 12px;font-size:15px}
.bar select{background:var(--card);border:1px solid var(--line);color:var(--txt);border-radius:12px;padding:10px;font-size:14px}
.btn{background:linear-gradient(180deg,#2FD3FF,#0E9BD8);border:0;color:#03263B;font-weight:700;padding:10px 16px;border-radius:12px;cursor:pointer;font-size:14px}
.btn.ghost{background:var(--card);color:var(--cyan);border:1px solid var(--line)}
.btn.on{background:linear-gradient(180deg,#FFE45C,#F5C400);color:#3A2E00}
.count{color:var(--mut);font-size:13px}
main{max-width:1100px;margin:0 auto}
.grid{display:grid;grid-template-columns:repeat(auto-fill,minmax(160px,1fr));gap:14px}
.card{background:linear-gradient(180deg,var(--card2),var(--card));border:1px solid var(--line);border-radius:16px;overflow:hidden;display:flex;flex-direction:column}
.thumb{position:relative;aspect-ratio:4/3;background:#071A2E;display:flex;align-items:center;justify-content:center;cursor:pointer;overflow:hidden}
.thumb img{width:100%;height:100%;object-fit:cover;display:block}
.thumb svg{width:54px;height:54px;fill:var(--cyan);filter:drop-shadow(0 4px 8px rgba(0,0,0,.5))}
.thumb.folder svg{fill:var(--lime)}
.play{position:absolute;inset:0;display:flex;align-items:center;justify-content:center;pointer-events:none}
.play i{width:46px;height:46px;border-radius:50%;background:rgba(3,20,38,.72);border:2px solid var(--cyan);display:flex;align-items:center;justify-content:center}
.play i::after{content:'';border-left:14px solid #fff;border-top:9px solid transparent;border-bottom:9px solid transparent;margin-left:4px}
.dur{position:absolute;right:6px;bottom:6px;background:rgba(0,0,0,.75);color:#fff;font-size:11px;padding:2px 6px;border-radius:6px}
.meta{padding:10px 12px 4px}.name{font-size:14px;font-weight:600;word-break:break-word;line-height:1.25}
.info{color:var(--mut);font-size:12px;margin-top:3px}
.acts{display:flex;gap:6px;padding:8px 12px 12px;margin-top:auto;flex-wrap:wrap}
.acts a,.acts button{flex:1;text-align:center;text-decoration:none;font-size:13px;font-weight:700;padding:8px 6px;border-radius:10px;cursor:pointer}
.acts .view{background:linear-gradient(180deg,#2FD3FF,#0E9BD8);color:#03263B;border:0}
.acts .dl{background:transparent;color:var(--cyan);border:1px solid var(--line)}
.acts .del{background:transparent;color:#FF7A7A;border:1px solid #7E2A2A;flex:0 0 auto}
.list{display:flex;flex-direction:column;gap:8px}
.list .card{flex-direction:row;align-items:stretch}
.list .thumb{aspect-ratio:auto;width:104px;flex:0 0 104px}
.list .thumb svg{width:38px;height:38px}
.list .meta{flex:1}.list .acts{align-items:center}
.empty{color:var(--mut);padding:30px 0;text-align:center}
.up{background:var(--card);border:1px dashed var(--line);border-radius:16px;padding:16px;margin-top:20px}
footer{max-width:1100px;margin:26px auto 0;color:var(--mut);font-size:12px;text-align:center}
.modal{position:fixed;inset:0;background:rgba(2,8,18,.94);display:none;align-items:center;justify-content:center;flex-direction:column;z-index:50;padding:16px}
.modal.open{display:flex}
.modal img{max-width:96vw;max-height:78vh;border-radius:12px}
.modal video{max-width:96vw;max-height:78vh;border-radius:12px;background:#000}
.modal audio{width:min(520px,92vw)}
.mtitle{margin:10px 0;font-size:15px;text-align:center;word-break:break-word}
.mbar{display:flex;gap:8px;flex-wrap:wrap;justify-content:center}
.mbar button,.mbar a{background:var(--card2);color:var(--txt);border:1px solid var(--line);border-radius:10px;padding:9px 14px;font-size:14px;cursor:pointer;text-decoration:none}
@media (max-width:560px){.grid{grid-template-columns:repeat(auto-fill,minmax(132px,1fr))}body{padding:14px 10px 32px}}
''';

  String _exploreRootPage() {
    final cards = StringBuffer();
    for (final f in sharedFolders) {
      cards.write('<div class="card"><div class="thumb folder" '
          'onclick="location.href=\'/explore/${_folderToken(f)}\'">'
          '${_kindIcon('folder')}</div>'
          '<div class="meta"><div class="name">${_esc(_base(f))}</div>'
          '<div class="info">Carpeta compartida</div></div>'
          '<div class="acts"><a class="view" href="/explore/${_folderToken(f)}">Abrir</a></div></div>');
    }
    return '<!DOCTYPE html><html lang="es"><head><meta charset="utf-8">'
        '<meta name="viewport" content="width=device-width,initial-scale=1">'
        '<title>MauriExplorerAr · Explorar</title><style>$_exploreCss</style></head><body>'
        '<header><h1>Explorar ${_esc(_deviceName())}</h1>'
        '<p class="sub">Creado por Mauricio Flores · '
        '<span class="badge">${exploreWrite ? 'lectura y escritura' : 'solo lectura'}</span></p></header>'
        '<main>${sharedFolders.isEmpty ? '<p class="empty">No hay carpetas compartidas todavía.</p>' : '<div class="grid">$cards</div>'}</main>'
        '<footer>MauriExplorerAr · Creado por Mauricio Flores</footer>'
        '</body></html>';
  }

  Future<String> _exploreDirPage(String token, String rel, String target) async {
    final raw = <FileSystemEntity>[];
    await for (final e in Directory(target).list(followLinks: false)) {
      if (!_base(e.path).startsWith('.')) raw.add(e);
    }
    final rows = <Map<String, dynamic>>[];
    for (final e in raw) {
      final isDir = e is Directory;
      var size = 0;
      var modified = DateTime.fromMillisecondsSinceEpoch(0);
      try {
        final st = await e.stat();
        size = st.size;
        modified = st.modified;
      } catch (_) {}
      rows.add({
        'name': _base(e.path),
        'dir': isDir,
        'size': size,
        'modified': modified,
        'kind': _kindFor(_base(e.path), isDir),
      });
    }
    rows.sort((a, b) {
      if (a['dir'] != b['dir']) return a['dir'] == true ? -1 : 1;
      return '${a['name']}'.toLowerCase().compareTo('${b['name']}'.toLowerCase());
    });
    String hrefFor(String name) =>
        '/explore/$token${rel.isEmpty ? '' : '/${rel.split('/').map(Uri.encodeComponent).join('/')}'}'
        '/${Uri.encodeComponent(name)}';
    // Migas de pan
    final crumbs = StringBuffer('<a href="/explore">Carpetas compartidas</a>');
    final rootName = _base(_folderFromToken(token) ?? target);
    crumbs.write(' <span>›</span> ');
    if (rel.isEmpty) {
      crumbs.write('<span>${_esc(rootName)}</span>');
    } else {
      crumbs.write('<a href="/explore/$token">${_esc(rootName)}</a>');
      final parts = rel.split('/');
      for (var i = 0; i < parts.length; i++) {
        crumbs.write(' <span>›</span> ');
        if (i == parts.length - 1) {
          crumbs.write('<span>${_esc(parts[i])}</span>');
        } else {
          final sub = parts.sublist(0, i + 1).map(Uri.encodeComponent).join('/');
          crumbs.write('<a href="/explore/$token/$sub">${_esc(parts[i])}</a>');
        }
      }
    }
    final cards = StringBuffer();
    for (final r in rows) {
      final name = r['name'] as String;
      final isDir = r['dir'] == true;
      final kind = r['kind'] as String;
      final href = hrefFor(name);
      final size = r['size'] as int;
      final modified = r['modified'] as DateTime;
      final info = isDir
          ? 'Carpeta · ${_fmtDate(modified)}'
          : '${fmtSize(size)} · ${_fmtDate(modified)}';
      final thumb = isDir
          ? _kindIcon('folder')
          : (_thumbKinds.contains(kind)
              ? '<img loading="lazy" src="$href?thumb=1" alt="" '
                  'onerror="this.outerHTML=window.__icon(\'$kind\')">'
              : _kindIcon(kind));
      final play = kind == 'video' ? '<span class="play"><i></i></span>' : '';
      final dur = (kind == 'video' || kind == 'audio')
          ? '<span class="dur" data-dur="$href"></span>'
          : '';
      final viewLabel = switch (kind) {
        'folder' => 'Abrir',
        'video' => 'Reproducir',
        'audio' => 'Escuchar',
        'image' => 'Ver',
        'pdf' => 'Leer',
        _ => 'Abrir',
      };
      cards.write('<div class="card" data-name="${_esc(name.toLowerCase())}" '
          'data-size="$size" data-date="${modified.millisecondsSinceEpoch}" '
          'data-kind="$kind" data-dir="${isDir ? 1 : 0}">'
          '<div class="thumb${isDir ? ' folder' : ''}" data-open="$href" data-kind="$kind">$thumb$play$dur</div>'
          '<div class="meta"><div class="name">${_esc(name)}</div>'
          '<div class="info">$info</div></div>'
          '<div class="acts">'
          '<button class="view" data-open="$href" data-kind="$kind">$viewLabel</button>');
      if (!isDir) {
        cards.write('<a class="dl" href="$href">Descargar</a>');
      }
      if (exploreWrite && !(rel.isEmpty && isDir && false)) {
        cards.write('<button class="del" data-del="$href" data-name="${_esc(name)}">Borrar</button>');
      }
      cards.write('</div></div>');
    }
    final up = exploreWrite
        ? '<div class="up"><h3 style="margin:0 0 10px">Subir archivos aquí</h3>'
            '<input type="file" id="f" multiple> '
            '<button class="btn" id="upBtn">Subir</button><p id="s" class="sub"></p></div>'
        : '';
    return '<!DOCTYPE html><html lang="es"><head><meta charset="utf-8">'
        '<meta name="viewport" content="width=device-width,initial-scale=1">'
        '<title>${_esc(_base(target))} · MauriExplorerAr</title>'
        '<style>$_exploreCss</style>'
        // __icon en el head: las miniaturas que fallen antes de que
        // cargue el script principal también caen al icono de reserva.
        '<script>window.__icon=function(k){var p={image:\'M4 5h16a1 1 0 011 1v12a1 1 0 01-1 1H4a1 1 0 01-1-1V6a1 1 0 011-1zm4 3a2 2 0 100 4 2 2 0 000-4zm-3 9l4.5-4.5 3 3L17 11l3 3v3z\',video:\'M4 5h16a1 1 0 011 1v12a1 1 0 01-1 1H4a1 1 0 01-1-1V6a1 1 0 011-1zm6 4v6l5-3z\',audio:\'M9 18V6l10-2v11.5a3.5 3.5 0 11-2-3.16V6.6L11 8v10.5A3.5 3.5 0 119 18z\',pdf:\'M6 2h8l5 5v13a2 2 0 01-2 2H6a2 2 0 01-2-2V4a2 2 0 012-2zm7 1v4h4z\',doc:\'M6 2h8l5 5v13a2 2 0 01-2 2H6a2 2 0 01-2-2V4a2 2 0 012-2zm7 1v4h4zM8 12h8v2H8zm0 4h8v2H8z\',apk:\'M7 4h10a2 2 0 012 2v12a2 2 0 01-2 2H7a2 2 0 01-2-2V6a2 2 0 012-2zm3 6v4h4v-4z\',file:\'M6 2h8l5 5v13a2 2 0 01-2 2H6a2 2 0 01-2-2V4a2 2 0 012-2zm7 1v4h4z\'};return \'<svg viewBox="0 0 24 24"><path d="\'+(p[k]||p.file)+\'"/></svg>\';};</script>'
        '</head><body>'
        '<header><h1>${_esc(_base(target))}</h1>'
        '<p class="sub">${_esc(_deviceName())} · '
        '<span class="badge">${exploreWrite ? 'lectura y escritura' : 'solo lectura'}</span></p>'
        '<nav class="crumbs">$crumbs</nav></header>'
        '<div class="bar">'
        '<input type="search" id="q" placeholder="Buscar en esta carpeta…">'
        '<select id="sort"><option value="name">Nombre</option>'
        '<option value="date">Fecha</option><option value="size">Tamaño</option>'
        '<option value="type">Tipo</option></select>'
        '<button class="btn ghost" id="dirBtn" title="Cambiar sentido">↓</button>'
        '<button class="btn ghost on" id="gridBtn">Cuadrícula</button>'
        '<button class="btn ghost" id="listBtn">Lista</button>'
        '<span class="count" id="count"></span></div>'
        '<main><div class="grid" id="cards">$cards</div>'
        '<p class="empty" id="empty" style="display:none">Nada que mostrar.</p>$up</main>'
        '<div class="modal" id="modal"><div id="mbody"></div>'
        '<div class="mtitle" id="mtitle"></div>'
        '<div class="mbar"><button id="mprev">‹ Anterior</button>'
        '<a id="mdl" href="#">Descargar</a>'
        '<button id="mnext">Siguiente ›</button>'
        '<button id="mclose">Cerrar</button></div></div>'
        '<footer>MauriExplorerAr · Creado por Mauricio Flores</footer>'
        '<script>${_exploreJs()}</script></body></html>';
  }

  String _exploreJs() => r'''
window.__icon=function(k){var p={image:'M4 5h16a1 1 0 011 1v12a1 1 0 01-1 1H4a1 1 0 01-1-1V6a1 1 0 011-1zm4 3a2 2 0 100 4 2 2 0 000-4zm-3 9l4.5-4.5 3 3L17 11l3 3v3z',video:'M4 5h16a1 1 0 011 1v12a1 1 0 01-1 1H4a1 1 0 01-1-1V6a1 1 0 011-1zm6 4v6l5-3z',audio:'M9 18V6l10-2v11.5a3.5 3.5 0 11-2-3.16V6.6L11 8v10.5A3.5 3.5 0 119 18z',pdf:'M6 2h8l5 5v13a2 2 0 01-2 2H6a2 2 0 01-2-2V4a2 2 0 012-2zm7 1v4h4z',doc:'M6 2h8l5 5v13a2 2 0 01-2 2H6a2 2 0 01-2-2V4a2 2 0 012-2zm7 1v4h4zM8 12h8v2H8zm0 4h8v2H8z',apk:'M7 4h10a2 2 0 012 2v12a2 2 0 01-2 2H7a2 2 0 01-2-2V6a2 2 0 012-2zm3 6v4h4v-4z',file:'M6 2h8l5 5v13a2 2 0 01-2 2H6a2 2 0 01-2-2V4a2 2 0 012-2zm7 1v4h4z'};return '<svg viewBox="0 0 24 24"><path d="'+(p[k]||p.file)+'"/></svg>';};
var cardsEl=document.getElementById('cards'),q=document.getElementById('q'),sort=document.getElementById('sort'),count=document.getElementById('count'),empty=document.getElementById('empty');
var asc=true;
function cards(){return Array.prototype.slice.call(cardsEl.querySelectorAll('.card'));}
function refresh(){var t=q.value.trim().toLowerCase();var n=0;cards().forEach(function(c){var show=!t||c.dataset.name.indexOf(t)>=0;c.style.display=show?'':'none';if(show)n++;});count.textContent=n+' elemento(s)';empty.style.display=n?'none':'';}
function applySort(){var k=sort.value;var list=cards();list.sort(function(a,b){var da=a.dataset.dir==='1',db=b.dataset.dir==='1';if(da!==db)return da?-1:1;var r=0;if(k==='name')r=a.dataset.name<b.dataset.name?-1:1;else if(k==='date')r=(+a.dataset.date)-(+b.dataset.date);else if(k==='size')r=(+a.dataset.size)-(+b.dataset.size);else r=a.dataset.kind<b.dataset.kind?-1:(a.dataset.kind>b.dataset.kind?1:(a.dataset.name<b.dataset.name?-1:1));return asc?r:-r;});list.forEach(function(c){cardsEl.appendChild(c);});}
q.addEventListener('input',refresh);
sort.addEventListener('change',function(){applySort();refresh();});
document.getElementById('dirBtn').addEventListener('click',function(){asc=!asc;this.textContent=asc?'↓':'↑';applySort();});
var gridBtn=document.getElementById('gridBtn'),listBtn=document.getElementById('listBtn');
function setView(list){cardsEl.className=list?'list':'grid';gridBtn.classList.toggle('on',!list);listBtn.classList.toggle('on',list);try{localStorage.setItem('mauriView',list?'list':'grid');}catch(e){}}
gridBtn.addEventListener('click',function(){setView(false);});
listBtn.addEventListener('click',function(){setView(true);});
try{if(localStorage.getItem('mauriView')==='list')setView(true);}catch(e){}
function fmtDur(ms){if(!ms||ms<=0)return '';var s=Math.floor(ms/1000),h=Math.floor(s/3600),m=Math.floor(s%3600/60),ss=s%60;var mm=h>0?('0'+m).slice(-2):''+m;return (h>0?h+':':'')+mm+':'+('0'+ss).slice(-2);}
var io=('IntersectionObserver' in window)?new IntersectionObserver(function(es){es.forEach(function(en){if(!en.isIntersecting)return;var el=en.target;io.unobserve(el);fetch(el.dataset.dur+'?info=1').then(function(r){return r.json();}).then(function(j){var d=fmtDur(j.dur);if(d)el.textContent=d;else el.remove();}).catch(function(){el.remove();});});},{rootMargin:'200px'}):null;
document.querySelectorAll('[data-dur]').forEach(function(el){if(io)io.observe(el);else el.remove();});
var modal=document.getElementById('modal'),mbody=document.getElementById('mbody'),mtitle=document.getElementById('mtitle'),mdl=document.getElementById('mdl');
var images=[];var cur=-1;
function nameOf(href){try{return decodeURIComponent(href.split('/').pop());}catch(e){return href;}}
function openModal(html,title,href){mbody.innerHTML=html;mtitle.textContent=title;mdl.href=href;modal.classList.add('open');}
function closeModal(){modal.classList.remove('open');mbody.innerHTML='';cur=-1;}
function showImage(i){if(i<0||i>=images.length)return;cur=i;var href=images[i];openModal('<img src="'+href+'?view=1" alt="">',nameOf(href),href);}
function openItem(href,kind){
  if(kind==='folder'){location.href=href;return;}
  if(kind==='image'){images=cards().filter(function(c){return c.dataset.kind==='image'&&c.style.display!=='none';}).map(function(c){return c.querySelector('[data-open]').dataset.open;});showImage(images.indexOf(href));return;}
  if(kind==='video'){cur=-1;openModal('<video controls autoplay playsinline src="'+href+'?view=1"></video>',nameOf(href),href);return;}
  if(kind==='audio'){cur=-1;openModal('<audio controls autoplay src="'+href+'?view=1"></audio>',nameOf(href),href);return;}
  if(kind==='pdf'){window.open(href+'?view=1','_blank');return;}
  location.href=href;
}
document.addEventListener('click',function(ev){
  var del=ev.target.closest('[data-del]');
  if(del){if(confirm('¿Borrar '+del.dataset.name+'?'))fetch(del.dataset.del+'?delete=1',{method:'POST'}).then(function(){location.reload();});return;}
  var op=ev.target.closest('[data-open]');
  if(op){openItem(op.dataset.open,op.dataset.kind);}
});
document.getElementById('mclose').addEventListener('click',closeModal);
document.getElementById('mprev').addEventListener('click',function(){if(cur>0)showImage(cur-1);});
document.getElementById('mnext').addEventListener('click',function(){if(cur>=0&&cur<images.length-1)showImage(cur+1);});
modal.addEventListener('click',function(ev){if(ev.target===modal)closeModal();});
document.addEventListener('keydown',function(ev){if(!modal.classList.contains('open'))return;if(ev.key==='Escape')closeModal();if(ev.key==='ArrowLeft'&&cur>0)showImage(cur-1);if(ev.key==='ArrowRight'&&cur>=0&&cur<images.length-1)showImage(cur+1);});
var upBtn=document.getElementById('upBtn');
if(upBtn){upBtn.addEventListener('click',async function(){var fs=document.getElementById('f').files;var s=document.getElementById('s');for(var i=0;i<fs.length;i++){s.textContent='Subiendo '+fs[i].name+'…';await fetch(location.pathname+'?upload='+encodeURIComponent(fs[i].name),{method:'POST',body:fs[i]});}location.reload();});}
refresh();
''';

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
  /// v2.0.24: comprueba que el par responde antes de enviar y
  /// traduce el fallo a una causa legible. Devuelve null si el
  /// par está listo, o el mensaje de error.
  Future<String?> _preflight(String peerIp, int peerPort,
      {required bool discovered}) async {
    final client = HttpClient();
    client.connectionTimeout = const Duration(seconds: 4);
    try {
      final req = await client
          .getUrl(Uri.parse('http://$peerIp:$peerPort/ping'))
          .timeout(const Duration(seconds: 4));
      final resp = await req.close().timeout(const Duration(seconds: 4));
      await resp.drain<void>();
      if (resp.statusCode == HttpStatus.ok) return null;
      return 'El otro dispositivo respondió HTTP ${resp.statusCode}: '
          'comprueba que tiene «Red local» abierta.';
    } on TimeoutException {
      return discovered
          ? 'Sin respuesta de $peerIp aunque se descubrió en la red: '
              'puede que tu router aísle los dispositivos entre sí '
              '(aislamiento AP) o que el otro haya salido de la WiFi.'
          : 'Sin respuesta de $peerIp: comprueba que ambos estáis en '
              'la misma WiFi y que el otro tiene «Red local» abierta.';
    } on SocketException catch (e) {
      final refused = e.osError?.errorCode == 111 ||
          e.message.contains('Connection refused');
      return refused
          ? 'Conexión rechazada en $peerIp:$peerPort: el otro '
              'dispositivo no tiene «Red local» abierta o usa otro puerto.'
          : 'No se pudo conectar con $peerIp ($e). '
              '¿Estáis en la misma WiFi?';
    } catch (e) {
      return 'No se pudo conectar con $peerIp: $e';
    } finally {
      client.close(force: true);
    }
  }

  Future<void> sendTo(
      String peerIp, int peerPort, String peerName, List<String> paths,
      {bool discovered = false}) async {
    final files = await expandToFiles(paths);
    // Preflight: si el par no responde, un solo error claro en
    // vez de fallar archivo a archivo sin explicación.
    final preError = await _preflight(peerIp, peerPort,
        discovered: discovered);
    if (preError != null) {
      for (final p in files) {
        final file = File(p);
        if (!await file.exists()) continue;
        final t = Transfer(_base(p), await file.length(),
            sending: true, peer: peerName)
          ..finished = true
          ..error = preError;
        transfers.insert(0, t);
        await _recordHistory(t);
      }
      _notify();
      return;
    }
    for (final p in files) {
      final file = File(p);
      if (!await file.exists()) continue;
      final total = await file.length();
      final t = Transfer(_base(p), total, sending: true, peer: peerName);
      transfers.insert(0, t);
      _notify();
      final client = HttpClient();
      client.connectionTimeout = const Duration(seconds: 5);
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
        if (!t.ok) {
          t.error = resp.statusCode == HttpStatus.forbidden
              ? 'El otro dispositivo no acepta archivos ahora '
                  '(servicio de recepción apagado).'
              : 'HTTP ${resp.statusCode}';
        }
      } on TimeoutException {
        t.finished = true;
        if (!t.cancelled) {
          t.error = 'Tiempo agotado enviando a $peerIp: la conexión '
              'se cortó o la WiFi dejó de responder.';
        }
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

  StreamSubscription<StorageSnapshot>? _volSub;

  @override
  void initState() {
    super.initState();
    path = widget.initial;
    storageRoots().then((r) { if (mounted) setState(() => roots = r); });
    _volSub = Native.volumeEvents.listen((_) async {
      final r = await storageRoots();
      if (!mounted) return;
      setState(() => roots = r);
      // USB desconectada con el selector abierto: fuera su raíz
      // muerta y su capacidad; volver al interno (v2.0.30).
      if (!r.any((root) => isInside(path, root.$1))) {
        path = primaryRoot;
        selected.removeWhere((p) => !isInside(p, primaryRoot));
        _load();
      }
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
    _msg('Enviando a ${peer.name}…');
    await node.sendTo(peer.ip, peer.port, peer.name, [...toSend],
        discovered: true);
    if (!mounted) return;
    final failed = node.transfers.where((t) => t.error != null).firstOrNull;
    if (failed != null) {
      _msg(failed.error!);
    } else {
      _msg('Enviado a ${peer.name}');
    }
  }

  Future<void> _sendManual() async {
    if (!node.lanAvailable) {
      _msg('Sin conexión WiFi: conéctate a la misma WiFi que el '
          'otro dispositivo para enviar por red local.');
      return;
    }
    var text = manualCtrl.text.trim();
    if (text.isEmpty) {
      _msg('Elige un dispositivo de «Dispositivos cercanos» o '
          'escribe su dirección (IP o IP:puerto)');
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
    _msg('Enviando a $ip…');
    await node.sendTo(ip, port, ip, [...toSend]);
    if (!mounted) return;
    final failed = node.transfers.where((t) => t.error != null).firstOrNull;
    if (failed != null) {
      _msg(failed.error!);
    } else {
      _msg('Enviado a $ip');
    }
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
                    ? (node.lanAvailable
                        ? 'Recibiendo en ${node.address}\n'
                            'Red: ${ifaceKindLabel(node.lanIface ?? '')} · '
                            'Los archivos llegan a Descargas/MauriExplorerAr'
                        : 'Servidor encendido, pero sin red WiFi')
                    : 'Servidor detenido',
                textAlign: TextAlign.center,
                style: const TextStyle(color: Colors.white70)),
            if (node.running && !node.lanAvailable) ...[
              const SizedBox(height: 10),
              Container(
                decoration: card3d(accent: kGold),
                padding: const EdgeInsets.all(12),
                child: const Text(
                    'Este dispositivo no está en una red WiFi '
                    '(solo datos móviles). La red local necesita '
                    'WiFi: conéctate a la misma WiFi que el otro '
                    'dispositivo y la dirección aparecerá sola.',
                    textAlign: TextAlign.center,
                    style: TextStyle(color: kGold, fontSize: 13)),
              ),
            ],
            if (node.running &&
                node.lanOptions.where((c) => c.lanUsable).length > 1) ...[
              const SizedBox(height: 10),
              Wrap(
                spacing: 8,
                alignment: WrapAlignment.center,
                children: [
                  for (final c
                      in node.lanOptions.where((c) => c.lanUsable))
                    ChoiceChip(
                      label: Text(c.label),
                      selected: c.iface == node.lanIface,
                      onSelected: (_) => node.setLanIface(c.iface),
                    ),
                ],
              ),
            ],
            if (node.running && node.lanAvailable) ...[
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
          Text(node.discoveryStatus,
              style: TextStyle(
                  color: (node.discoveryError != null || !node.lanAvailable)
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
  // v2.0.21: ruta de señalización en uso («mauri-archivos»…).
  String routeLabel = '';
  String? code;
  String status = 'Crea una sala o únete con un código.';
  bool connected = false;
  bool busy = false;
  late List<String> toSend;
  final codeCtrl = TextEditingController();
  final List<Transfer> transfers = [];

  // v2.0.23: señalización por sondeo (jerezflix) o WebSocket
  // (Cloudflare), con la misma interfaz.
  SignalingTransport? _sig;
  String _myCid = '';
  // v2.0.23: cid del otro dispositivo, para el relay dirigido
  // (to/from) igual por sondeo que por WebSocket.
  String? _peerCid;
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
    _sig?.close();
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

  /// v2.0.23: /api/ice desde la ruta de la sala (jerezflix lo
  /// proxifica a Cloudflare); si esa ruta falla, se prueba el
  /// resto sin cambiar la ruta de la sala.
  Future<Map<String, dynamic>> _iceJson() async {
    Object? lastErr;
    final cands = await PasaRoutes.candidates(workerUrl,
        first: PasaRoutes.asRoute(workerUrl));
    for (final route in cands) {
      try {
        return await PasaRoutes.httpJson(route.base, 'GET', '/api/ice');
      } catch (e) {
        lastErr = e;
      }
    }
    throw lastErr ?? Exception('sin respuesta del servidor');
  }

  void _attachSignaling(SignalingTransport transport, PasaRoute route) {
    _sig = transport;
    workerUrl = route.base;
    routeLabel = route.displayLabel;
    unawaited(PasaRoutes.remember(route.base));
    transport.messages.listen(_onSignal,
        onError: (Object e) => _setStatus('Señalización: $e'),
        onDone: () {
          if (!connected) _setStatus('Señalización cerrada.');
        });
    _pingTimer?.cancel();
    _pingTimer = Timer.periodic(const Duration(seconds: 25), (_) {
      unawaited(_sig?.send({'type': 'ping'}) ?? Future<void>.value());
    });
    if (mounted) setState(() {});
  }

  Future<void> _createRoom() async {
    setState(() => busy = true);
    try {
      await _closePeer();
      _myCid = _randomId();
      // v2.0.23: crear la sala y entrar como anfitrión por la
      // primera ruta viva (jerezflix por sondeo; Cloudflare de
      // reserva). Crear y entrar van en la misma ruta: la sala
      // vive en el servidor de esa ruta.
      Object? lastErr;
      for (final route in await PasaRoutes.candidates(workerUrl)) {
        if (!mounted) return;
        if (!await PasaRoutes.probe(route.base)) {
          _setStatus('Ruta ${route.displayLabel} sin respuesta; '
              'probando la siguiente…');
          continue;
        }
        try {
          final res =
              await PasaRoutes.httpJson(route.base, 'POST', '/api/rooms');
          final newCode = (res['code'] as String).toUpperCase();
          final transport =
              await _connectRoute(route, newCode, _myCid, 'host');
          setState(() {
            code = newCode;
            connected = false;
          });
          _attachSignaling(transport, route);
          _setStatus('En la sala $newCode por la ruta $routeLabel. '
              'Comparte el código o el QR y espera al otro dispositivo…');
          return;
        } catch (e) {
          lastErr = e;
        }
      }
      throw lastErr ?? Exception('ninguna ruta respondió');
    } catch (e) {
      _setStatus('No se pudo crear la sala: $e');
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> _joinRoom(String input) async {
    // Acepta el código suelto o el enlace compartido (que trae
    // su ruta: se prueba primero).
    final parsed = PasaRoutes.parseSharedInput(input);
    final roomCode = parsed.code;
    if (roomCode.length < 4) {
      _setStatus('Escribe el código de la sala o pega el enlace.');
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
      _myCid = _randomId();
      // v2.0.23: escaneo de rutas como invitado: si en 6 s no
      // hay anfitrión en una ruta, se sale y se prueba la
      // siguiente (jerezflix primero, Cloudflare de reserva).
      final routes =
          await PasaRoutes.candidates(workerUrl, first: parsed.route);
      PasaRoute? foundRoute;
      final transport = await _joinScanningAsGuest(
        routes: routes,
        code: roomCode,
        cid: _myCid,
        onMessage: _onSignal,
        onError: (Object e) => _setStatus('Señalización: $e'),
        onTrying: (route) {
          foundRoute = route;
          _setStatus('Buscando la sala $roomCode por la ruta '
              '${route.displayLabel}…');
        },
        onSkip: (route) => _setStatus('Ruta ${route.displayLabel} sin '
            'anfitrión; probando la siguiente…'),
      );
      if (transport == null || foundRoute == null) {
        throw Exception('no se encontró al anfitrión en ninguna ruta. '
            'Comprueba el código y que el otro dispositivo siga en la sala.');
      }
      // El escaneo ya entrega los mensajes; aquí solo se fija la
      // ruta y el ping (sin suscribir dos veces).
      _sig = transport;
      workerUrl = foundRoute!.base;
      routeLabel = foundRoute!.displayLabel;
      await PasaRoutes.remember(foundRoute!.base);
      _pingTimer?.cancel();
      _pingTimer = Timer.periodic(const Duration(seconds: 25), (_) {
        unawaited(_sig?.send({'type': 'ping'}) ?? Future<void>.value());
      });
      if (mounted) setState(() {});
      _setStatus('En la sala $roomCode por la ruta $routeLabel. '
          'Conectando con el otro dispositivo…');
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
      await _sig?.close();
    } catch (_) {}
    _dc = null;
    _pc = null;
    _sig = null;
    _peerCid = null;
    _remoteSet = false;
    _pendingIce.clear();
    connected = false;
  }

  void _sendSignal(Map<String, dynamic> msg) {
    unawaited(_sig?.send(msg) ?? Future<void>.value());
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
      final res = await _iceJson();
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
        if (_peerCid != null) 'to': _peerCid,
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

  // v2.0.23: los mensajes llegan ya parseados, igual por
  // sondeo (jerezflix) que por WebSocket (Cloudflare).
  Future<void> _onSignal(Map<String, dynamic> msg) async {
    switch (msg['type']) {
      case 'joined':
        _myCid = '${msg['cid'] ?? _myCid}';
        final peers = msg['peers'];
        final count = (msg['peersCount'] as num?)?.toInt() ??
            (peers is List ? peers.length : (peers as num?)?.toInt() ?? 1);
        _setStatus(count >= 2
            ? 'El otro dispositivo ya está en la sala, conectando…'
            : 'En la sala ${code ?? ''}. Esperando al otro dispositivo…');
        break;
      case 'pong':
        break;
      case 'peer-joined':
        final joinedCid = '${msg['cid'] ?? ''}';
        if (joinedCid.isNotEmpty && joinedCid != _myCid) {
          _peerCid ??= joinedCid;
        }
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
          if (_peerCid != null) 'to': _peerCid,
          'sdp': {'type': offer.type, 'sdp': offer.sdp},
        });
        break;
      case 'offer':
        final from = msg['from'];
        if (from is String && from.isNotEmpty) _peerCid = from;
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
          if (_peerCid != null) 'to': _peerCid,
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
      case 'peer-closing':
        if (!connected) {
          _setStatus('El otro dispositivo ha cerrado la sala.');
        }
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
            if (routeLabel.isNotEmpty)
              Text('Ruta: $routeLabel',
                  textAlign: TextAlign.center,
                  style: const TextStyle(
                      color: kCyan, fontSize: 13, fontWeight: FontWeight.w700)),
            const Text(
                'Si tu operadora bloquea una ruta, la app cambia sola a otra.',
                textAlign: TextAlign.center,
                style: TextStyle(color: Colors.white54, fontSize: 12)),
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
                labelText: 'Código o enlace de sala',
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
                  (node.activeExploreRequests == 1
                          ? 'Activo en segundo plano · 1 conexión ahora'
                          : 'Activo en segundo plano · ${node.activeExploreRequests} conexiones ahora') +
                      (node.internetGuests > 0
                          ? ' · ${node.internetGuests} invitado(s) por internet'
                          : ''),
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

/// v2.0.22 — MIME por extensión para el streaming por rangos
/// (explore-range): el navegador necesita el tipo correcto para
/// reproducir vídeo/audio sin descargar el archivo entero.
String exploreMimeFor(String name) {
  final ext = name.contains('.') ? name.split('.').last.toLowerCase() : '';
  switch (ext) {
    case 'mp4': case 'm4v': return 'video/mp4';
    case 'webm': return 'video/webm';
    case 'mov': return 'video/quicktime';
    case 'mkv': return 'video/x-matroska';
    case 'avi': return 'video/x-msvideo';
    case '3gp': return 'video/3gpp';
    case 'ts': return 'video/mp2t';
    case 'mp3': return 'audio/mpeg';
    case 'm4a': return 'audio/mp4';
    case 'ogg': case 'opus': return 'audio/ogg';
    case 'wav': return 'audio/wav';
    case 'flac': return 'audio/flac';
    case 'aac': return 'audio/aac';
    case 'jpg': case 'jpeg': return 'image/jpeg';
    case 'png': return 'image/png';
    case 'gif': return 'image/gif';
    case 'webp': return 'image/webp';
    case 'bmp': return 'image/bmp';
    case 'svg': return 'image/svg+xml';
    case 'pdf': return 'application/pdf';
    case 'txt': case 'md': case 'log': return 'text/plain';
    default: return 'application/octet-stream';
  }
}

/// v2.0.22 — marco binario de rango por el canal 'media':
/// 4 bytes id BE + 8 bytes offset BE + payload (≤64 KB).
Uint8List buildRangeFrame(int id, int offset, Uint8List payload) {
  final frame = Uint8List(12 + payload.length);
  final bd = ByteData.view(frame.buffer);
  bd.setUint32(0, id & 0xffffffff, Endian.big);
  bd.setUint64(4, offset, Endian.big);
  frame.setRange(12, frame.length, payload);
  return frame;
}

/// v2.0.22 — recorta offset/length pedidos al tamaño real.
({int start, int length}) clampExploreRange(int size, int offset, int? length) {
  final start = offset < 0 ? 0 : (offset > size ? size : offset);
  final avail = size - start;
  final len = (length == null || length <= 0 || length > avail) ? avail : length;
  return (start: start, length: len);
}

/// v2.0.22 — bytes confirmados por un range-ack. El invitado puede
/// mandar `received` como bytes recibidos de este rango o como
/// offset absoluto del archivo; se aceptan ambas lecturas.
int rangeAckedBytes(
    {required int received, required int startOffset, required int sentBytes}) {
  if (received < 0) return 0;
  final asAbsolute = received - startOffset;
  final acked = received > sentBytes && asAbsolute >= 0 ? asAbsolute : received;
  return acked < 0 ? 0 : (acked > sentBytes ? sentBytes : acked);
}

/// v2.0.22 — contrapresión de rangos: pausa con >4 MB sin confirmar.
bool rangeShouldPause(int sentBytes, int ackedBytes) =>
    sentBytes - ackedBytes > 4 * 1024 * 1024;

class _RangeTask {
  final int id;
  bool cancelled = false;
  int acked = 0;
  int sent = 0;
  int startOffset = 0;
  _RangeTask(this.id);
}

/// v2.0.22 — sesión de UN invitado en el anfitrión: su propio
/// PeerConnection, canales 'explorar' y 'media', PIN, transferencia
/// y rangos. El anfitrión atiende hasta 4 invitados a la vez
/// (web y app mezclados).
class _GuestSession {
  final String cid;
  RTCPeerConnection? pc;
  RTCDataChannel? dc;
  RTCDataChannel? media;
  bool connected = false;
  bool mediaOpen = false;
  bool remoteSet = false;
  bool pinOk = false;
  int pinAttempts = 0;
  bool blocked = false;
  String client = '';
  final List<RTCIceCandidate> pendingIce = [];
  String? putDir;
  // Envío de archivo (descarga del invitado)
  Completer<void>? readyWait;
  int acked = 0;
  bool sending = false;
  // Recepción de archivo (subida del invitado)
  IOSink? sink;
  String? recvDestPath;
  String? recvName;
  int recvTotal = 0, recvDone = 0, recvAcked = 0;
  bool receiving = false;
  final Map<int, _RangeTask> ranges = {};
  _GuestSession(this.cid);

  void send(Map<String, dynamic> m) {
    try {
      dc?.send(RTCDataChannelMessage(jsonEncode(m)));
    } catch (_) {}
  }

  void sendBinary(Uint8List b) {
    try {
      dc?.send(RTCDataChannelMessage.fromBinary(b));
    } catch (_) {}
  }

  void sendMedia(Uint8List b) {
    try {
      (mediaOpen && media != null ? media! : dc!)
          .send(RTCDataChannelMessage.fromBinary(b));
    } catch (_) {}
  }

  Future<void> close() async {
    for (final t in ranges.values) {
      t.cancelled = true;
    }
    ranges.clear();
    if (readyWait != null && !readyWait!.isCompleted) {
      readyWait!.completeError(StateError('invitado fuera'));
    }
    try {
      await sink?.close();
    } catch (_) {}
    sink = null;
    if (receiving && recvDestPath != null) {
      try {
        await File('${recvDestPath!}.part').delete();
      } catch (_) {}
      try {
        await File(recvDestPath!).delete();
      } catch (_) {}
    }
    receiving = false;
    try {
      await media?.close();
    } catch (_) {}
    try {
      await dc?.close();
    } catch (_) {}
    try {
      await pc?.close();
    } catch (_) {}
  }
}

class _InternetExploreState extends State<InternetExploreScreen> {
  final node = LocalNode.instance;
  String workerUrl = kDefaultWorkerUrl;
  // v2.0.21: ruta de señalización en uso («mauri-archivos»…).
  String routeLabel = '';
  String? code;
  String status = 'Sin conectar.';
  String route = '';
  bool connected = false;
  bool pinOk = false;
  final codeCtrl = TextEditingController();
  final pinCtrl = TextEditingController();
  // v2.0.23: señalización por sondeo (jerezflix) o WebSocket
  // (Cloudflare), con la misma interfaz.
  SignalingTransport? _sig;
  Timer? _ping;
  // v2.0.22: señalización multi-invitado (cid propio y del anfitrión).
  String _myCid = '';
  String? _hostCid;
  bool _legacyHost = false; // anfitrión viejo: oferta sin 'from'
  Future<List<dynamic>>? _iceFuture;
  // Anfitrión: una sesión por invitado.
  final Map<String, _GuestSession> _guests = {};
  // Invitado app: conexión única con el anfitrión.
  RTCPeerConnection? _pc;
  RTCDataChannel? _dc;
  RTCDataChannel? _dcMedia;
  bool _remoteSet = false;
  final List<RTCIceCandidate> _pendingIce = [];
  // Invitado: navegación remota
  int rootIdx = -1;
  String rel = '';
  List<Map<String, dynamic>> entries = [];
  bool remoteWrite = false;
  // v2.0.20: miniaturas remotas pedidas al anfitrión bajo demanda.
  final Map<String, Uint8List?> _thumbs = {};
  final Map<String, int> _durs = {};
  final Set<String> _thumbPending = {};

  void _requestThumb(String key, String childRel) {
    if (_thumbs.containsKey(key) || _thumbPending.contains(key)) return;
    _thumbPending.add(key);
    _send({'t': 'explore-thumb', 'root': rootIdx, 'rel': childRel});
  }
  // Invitado: transferencia de archivo (descarga / subida si escritura)
  IOSink? _sink;
  String? _recvDestPath;
  String? _recvName;
  int _recvTotal = 0, _recvDone = 0;
  Completer<void>? _readyWait;
  int _acked = 0;

  int get _guestCount => _guests.values.where((g) => g.connected).length;

  /// v2.0.22: enlace web completo con la ruta que respondió, para
  /// explorar desde el navegador fuera del WiFi.
  String get _webLink =>
      code == null ? '' : '$workerUrl/explorar.html#c=$code';

  void _syncGuestCount() {
    node.internetGuests = _guestCount;
    node._pushNotification(force: true);
    if (mounted) setState(() {});
  }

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
    for (final g in _guests.values) {
      g.close();
    }
    _guests.clear();
    if (widget.host) {
      node.internetGuests = 0;
      node.internetCode = '';
      node._pushNotification(force: true);
    }
    _dcMedia?.close();
    _dc?.close();
    _pc?.close();
    _sig?.close();
    codeCtrl.dispose();
    pinCtrl.dispose();
    super.dispose();
  }

  void _st(String s) { if (mounted) setState(() => status = s); }

  /// v2.0.23: /api/ice desde la ruta de la sala (jerezflix lo
  /// proxifica a Cloudflare); si esa ruta falla, se prueba el
  /// resto sin cambiar la ruta de la sala ni el enlace web.
  Future<Map<String, dynamic>> _iceJson() async {
    Object? lastErr;
    final cands = await PasaRoutes.candidates(workerUrl,
        first: PasaRoutes.asRoute(workerUrl));
    for (final route in cands) {
      try {
        return await PasaRoutes.httpJson(route.base, 'GET', '/api/ice');
      } catch (e) {
        lastErr = e;
      }
    }
    throw lastErr ?? Exception('sin respuesta del servidor');
  }

  void _attachSignaling(SignalingTransport transport, PasaRoute route,
      {bool alreadyListening = false}) {
    _sig = transport;
    workerUrl = route.base;
    routeLabel = route.displayLabel;
    unawaited(PasaRoutes.remember(route.base));
    if (!alreadyListening) {
      transport.messages.listen(_onSignal,
          onError: (Object e) => _st('Señalización: $e'));
    }
    _ping?.cancel();
    _ping = Timer.periodic(const Duration(seconds: 25), (_) {
      unawaited(_sig?.send({'type': 'ping'}) ?? Future<void>.value());
    });
    if (mounted) setState(() {});
  }

  Future<void> _createRoom() async {
    await _join('');
  }

  Future<void> _join(String input) async {
    // El invitado puede pegar el código o el enlace compartido
    // (que trae su ruta: se prueba primero). El anfitrión crea
    // la sala y entra como host por la primera ruta viva.
    final parsed = PasaRoutes.parseSharedInput(input);
    final room = widget.host ? '' : parsed.code;
    if (!widget.host && room.length < 4) {
      _st('Escribe el código o pega el enlace.');
      return;
    }
    // Cerrar la conexión anterior antes de reconectar (p. ej. tras un
    // PIN incorrecto): antes quedaban dos señalizaciones y un PC viejo.
    _ping?.cancel();
    for (final g in _guests.values.toList()) {
      await g.close();
    }
    _guests.clear();
    try { await _dcMedia?.close(); } catch (_) {}
    try { await _dc?.close(); } catch (_) {}
    try { await _pc?.close(); } catch (_) {}
    try { await _sig?.close(); } catch (_) {}
    _dcMedia = null;
    _dc = null;
    _pc = null;
    _sig = null;
    _remoteSet = false;
    _pendingIce.clear();
    _hostCid = null;
    _legacyHost = false;
    _iceFuture = null;
    _myCid = _randomId();
    connected = false;
    pinOk = false;
    if (!widget.host) setState(() => code = room);
    _st(widget.host
        ? 'Creando la sala…'
        : 'Entrando en la sala $room…');
    try {
      if (widget.host) {
        // v2.0.23: crear la sala y entrar como host en la misma
        // ruta (la sala vive en el servidor de esa ruta):
        // jerezflix por sondeo primero, Cloudflare de reserva.
        Object? lastErr;
        var joined = false;
        for (final route in await PasaRoutes.candidates(workerUrl)) {
          if (!mounted) return;
          if (!await PasaRoutes.probe(route.base)) {
            _st('Ruta ${route.displayLabel} sin respuesta; '
                'probando la siguiente…');
            continue;
          }
          try {
            final res =
                await PasaRoutes.httpJson(route.base, 'POST', '/api/rooms');
            final newCode = (res['code'] as String).toUpperCase();
            final transport =
                await _connectRoute(route, newCode, _myCid, 'host');
            setState(() => code = newCode);
            // v2.0.19: el código también se ve en la notificación
            // del servidor persistente.
            LocalNode.instance.internetCode = newCode;
            _syncGuestCount();
            _attachSignaling(transport, route);
            _st('Sala $newCode creada por la ruta $routeLabel. Comparte '
                'el enlace web o el código; esperando invitados…');
            joined = true;
            break;
          } catch (e) {
            lastErr = e;
          }
        }
        if (!joined) {
          throw lastErr ?? Exception('ninguna ruta respondió');
        }
      } else {
        // v2.0.23: escaneo de rutas como invitado: si en 6 s no
        // hay anfitrión en una ruta, se sale y se prueba la
        // siguiente.
        final routes =
            await PasaRoutes.candidates(workerUrl, first: parsed.route);
        PasaRoute? foundRoute;
        final transport = await _joinScanningAsGuest(
          routes: routes,
          code: room,
          cid: _myCid,
          onMessage: _onSignal,
          onError: (Object e) => _st('Señalización: $e'),
          onTrying: (route) {
            foundRoute = route;
            _st('Buscando al anfitrión de la sala $room por la ruta '
                '${route.displayLabel}…');
          },
          onSkip: (route) => _st('Ruta ${route.displayLabel} sin '
              'anfitrión; probando la siguiente…'),
        );
        if (transport == null || foundRoute == null) {
          throw Exception('no se encontró al anfitrión en ninguna ruta. '
              'Comprueba el código y que el otro dispositivo siga compartiendo.');
        }
        _attachSignaling(transport, foundRoute!, alreadyListening: true);
        _st('En la sala $room por la ruta $routeLabel. '
            'Conectando con el anfitrión…');
      }
    } catch (e) {
      _st('No se pudo entrar: $e');
    }
  }

  void _signal(Map<String, dynamic> m) {
    unawaited(_sig?.send(m) ?? Future<void>.value());
  }

  /// Servidores ICE (STUN + TURN de tu Cloudflare), pedidos una vez
  /// por sala y reutilizados por cada invitado.
  Future<List<dynamic>> _iceServers() {
    return _iceFuture ??= () async {
      List<dynamic> ice = [
        {'urls': ['stun:stun.cloudflare.com:3478', 'stun:stun.l.google.com:19302']}
      ];
      try {
        final res = await _iceJson();
        if (res['iceServers'] is List) ice = res['iceServers'] as List;
      } catch (_) {}
      return ice;
    }();
  }

  // ---------------- Anfitrión multi-invitado (v2.0.22) ----------------

  Future<void> _hostAddGuest(String cid) async {
    if (cid.isEmpty || cid == _myCid || _guests.containsKey(cid)) return;
    if (_guests.length >= 4) return; // capacidad: 1 anfitrión + 4 invitados
    final s = _GuestSession(cid);
    s.pinOk = node.explorePin.isEmpty;
    _guests[cid] = s;
    try {
      final ice = await _iceServers();
      final pc = await createPeerConnection(
          {'iceServers': ice, 'sdpSemantics': 'unified-plan'});
      s.pc = pc;
      pc.onIceCandidate = (c) {
        if (c.candidate == null || c.candidate!.isEmpty) return;
        _signal({
          'type': 'ice',
          'to': cid,
          'candidate': {
            'candidate': c.candidate,
            'sdpMid': c.sdpMid,
            'sdpMLineIndex': c.sdpMLineIndex
          }
        });
      };
      pc.onConnectionState = (st) {
        if (st == RTCPeerConnectionState.RTCPeerConnectionStateFailed) {
          _st('La conexión con un invitado falló: su red bloquea el '
              'directo y el relay no respondió.');
        }
      };
      final dc = await pc.createDataChannel(
          'explorar', RTCDataChannelInit()..ordered = true);
      s.dc = dc;
      _setupHostChannel(s, dc, isMedia: false);
      final media = await pc.createDataChannel(
          'media', RTCDataChannelInit()..ordered = true);
      s.media = media;
      _setupHostChannel(s, media, isMedia: true);
      final offer = await pc.createOffer();
      await pc.setLocalDescription(offer);
      _signal({
        'type': 'offer',
        'to': cid,
        'sdp': {'type': offer.type, 'sdp': offer.sdp}
      });
      _st('Invitado conectando… (${_guests.length} en la sala)');
      if (mounted) setState(() {});
    } catch (e) {
      _st('No se pudo conectar con un invitado: $e');
      await _hostRemoveGuest(cid);
    }
  }

  Future<void> _hostRemoveGuest(String cid) async {
    final s = _guests.remove(cid);
    if (s == null) return;
    await s.close();
    _syncGuestCount();
    _st(_guestCount == 0
        ? 'Un invitado ha salido. Sala abierta: comparte el enlace web o el código.'
        : 'Un invitado ha salido. Quedan $_guestCount conectado(s).');
  }

  /// Sesión destino de una señal entrante: por 'from' si viene; si no
  /// (invitado viejo v2.0.21, que no manda 'to'), la que espera
  /// respuesta o la única que haya.
  _GuestSession? _sessionForSignal(Map<String, dynamic> msg) {
    final from = msg['from'];
    if (from is String && _guests.containsKey(from)) return _guests[from];
    final pending = _guests.values.where((g) => !g.remoteSet).toList();
    if (pending.length == 1) return pending.first;
    if (_guests.length == 1) return _guests.values.first;
    return pending.isNotEmpty ? pending.first : null;
  }

  void _setupHostChannel(_GuestSession s, RTCDataChannel ch,
      {required bool isMedia}) {
    ch.onDataChannelState = (st) {
      final open = st == RTCDataChannelState.RTCDataChannelOpen;
      if (isMedia) {
        s.mediaOpen = open;
        return;
      }
      s.connected = open;
      _syncGuestCount();
      if (open) {
        _detectRoute(s.pc);
        _st('¡Conectados! $_guestCount invitado(s) explorando tus '
            'carpetas compartidas.');
      }
    };
    ch.onMessage = (m) => _onHostMsg(s, m, isMedia: isMedia);
  }

  Future<void> _detectRoute(RTCPeerConnection? pc) async {
    if (pc == null || route.isNotEmpty) return;
    try {
      final stats = await pc.getStats();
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

  Future<void> _hostList(_GuestSession s, int idx, String relPath) async {
    if (idx < 0) {
      s.send({'t': 'explore-entries', 'write': node.exploreWrite, 'entries': [
        for (var i = 0; i < node.sharedFolders.length; i++)
          {'name': _base(node.sharedFolders[i]), 'dir': true, 'root': i, 'size': 0}
      ]});
      return;
    }
    final target = await _confinedReal(idx, relPath);
    if (target == null) { s.send({'t': 'explore-error', 'msg': 'Ruta no permitida'}); return; }
    final out = <Map<String, dynamic>>[];
    try {
      await for (final e in Directory(target).list(followLinks: false)) {
        final name = _base(e.path);
        if (name.startsWith('.')) continue;
        var size = 0;
        var modified = 0;
        try {
          final st = await e.stat();
          size = st.size;
          modified = st.modified.millisecondsSinceEpoch;
        } catch (_) {}
        out.add({'name': name, 'dir': e is Directory, 'size': size,
          'modified': modified});
      }
    } catch (e) {
      s.send({'t': 'explore-error', 'msg': '$e'});
      return;
    }
    out.sort((a, b) {
      if (a['dir'] != b['dir']) return a['dir'] == true ? -1 : 1;
      return '${a['name']}'.toLowerCase().compareTo('${b['name']}'.toLowerCase());
    });
    s.send({'t': 'explore-entries', 'write': node.exploreWrite, 'entries': out});
  }

  Future<void> _sendFileToGuest(_GuestSession s, String path) async {
    final file = File(path);
    final total = await file.length();
    s.sending = true;
    s.acked = 0;
    s.readyWait = Completer<void>();
    s.send({'t': 'file-meta', 'name': _base(path), 'size': total});
    try {
      await s.readyWait!.future.timeout(const Duration(seconds: 60));
      final raf = await file.open();
      var sent = 0;
      while (sent < total) {
        while (sent - s.acked > 4 * 1024 * 1024 && s.connected) {
          await Future<void>.delayed(const Duration(milliseconds: 30));
        }
        if (!s.connected) break;
        final n = min(64 * 1024, total - sent);
        final buf = Uint8List(n);
        final read = await raf.readInto(buf);
        if (read <= 0) break;
        s.sendBinary(read == n ? buf : Uint8List.sublistView(buf, 0, read));
        sent += read;
      }
      await raf.close();
      s.send({'t': 'file-done'});
    } catch (e) {
      s.send({'t': 'explore-error', 'msg': 'No se pudo enviar el archivo: $e'});
      _st('Error enviando a un invitado: $e');
    } finally {
      s.sending = false;
    }
  }

  /// v2.0.22: streaming por rangos para el navegador (vídeo/audio
  /// sin descargar entero). range-meta y range-done por 'explorar';
  /// marcos binarios por 'media' con contrapresión range-ack.
  Future<void> _serveRange(_GuestSession s, Map<String, dynamic> msg) async {
    final idRaw = msg['id'];
    final id = idRaw is num ? idRaw.toInt() : int.tryParse('$idRaw') ?? 0;
    s.ranges[id]?.cancelled = true; // un rango nuevo con el mismo id cancela el anterior
    if (!s.pinOk) {
      s.send({'t': 'explore-error', 'msg': 'PIN requerido'});
      s.send({'t': 'range-done', 'id': id});
      return;
    }
    final target = await _confinedReal(
        (msg['root'] as num?)?.toInt() ?? -1, '${msg['rel'] ?? ''}');
    if (target == null || !await File(target).exists()) {
      s.send({'t': 'explore-error', 'msg': 'Archivo no encontrado'});
      s.send({'t': 'range-done', 'id': id});
      return;
    }
    final file = File(target);
    final size = await file.length();
    final r = clampExploreRange(size,
        (msg['offset'] as num?)?.toInt() ?? 0, (msg['length'] as num?)?.toInt());
    // Esperar a que 'media' abra (suele estar listo: el invitado
    // pide rangos tras explorar).
    var waited = 0;
    while (!s.mediaOpen && s.media != null && waited < 3000 && s.connected) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
      waited += 50;
    }
    s.send({
      't': 'range-meta',
      'id': id,
      'size': size,
      'mime': exploreMimeFor(_base(target)),
      'offset': r.start,
      'length': r.length
    });
    final task = _RangeTask(id)..startOffset = r.start;
    s.ranges[id] = task;
    final raf = await file.open();
    try {
      await raf.setPosition(r.start);
      var pos = r.start;
      final end = r.start + r.length;
      var chunks = 0;
      while (pos < end && !task.cancelled && s.connected && !s.blocked) {
        while (rangeShouldPause(task.sent, task.acked) &&
            !task.cancelled &&
            s.connected) {
          await Future<void>.delayed(const Duration(milliseconds: 30));
        }
        if (task.cancelled || !s.connected) break;
        final n = min(64 * 1024, end - pos);
        final buf = Uint8List(n);
        final read = await raf.readInto(buf);
        if (read <= 0) break;
        s.sendMedia(buildRangeFrame(
            id, pos, read == n ? buf : Uint8List.sublistView(buf, 0, read)));
        pos += read;
        task.sent += read;
        if (++chunks % 16 == 0) await Future<void>.delayed(Duration.zero);
      }
    } catch (_) {
      // El invitado se fue o el archivo cambió: se cierra el rango.
    } finally {
      await raf.close();
    }
    if (!task.cancelled) s.send({'t': 'range-done', 'id': id});
    if (identical(s.ranges[id], task)) s.ranges.remove(id);
  }

  Future<void> _onHostMsg(_GuestSession s, RTCDataChannelMessage message,
      {required bool isMedia}) async {
    if (s.blocked) return;
    if (message.isBinary) {
      // Subida del invitado: por 'explorar' (y por 'media' si es un
      // invitado viejo v2.0.21, cuyo canal activo acaba siendo media).
      if (s.receiving && s.sink != null) {
        s.sink!.add(message.binary);
        s.recvDone += message.binary.length;
        if (s.recvDone - s.recvAcked > 512 * 1024 ||
            s.recvDone >= s.recvTotal) {
          s.recvAcked = s.recvDone;
          s.send({'t': 'ack', 'received': s.recvDone});
        }
      }
      return;
    }
    Map<String, dynamic> msg;
    try { msg = jsonDecode(message.text) as Map<String, dynamic>; } catch (_) { return; }
    switch (msg['t']) {
      case 'hello':
        s.client = '${msg['client'] ?? ''}';
        if (node.explorePin.isEmpty) s.pinOk = true;
        s.send({
          't': 'hello-ok',
          'write': node.exploreWrite,
          'pinRequired': node.explorePin.isNotEmpty
        });
        break;
      case 'explore-pin':
        final ok = node.explorePin.isEmpty ||
            '${msg['pin'] ?? ''}' == node.explorePin;
        if (ok) {
          s.pinOk = true;
          s.pinAttempts = 0;
          s.send({'t': 'explore-pin-result', 'ok': true});
          await _hostList(s, -1, '');
        } else {
          s.pinAttempts++;
          s.send({'t': 'explore-pin-result', 'ok': false});
          if (s.pinAttempts >= 5) {
            // Bloqueo tras 5 fallos: aviso y cierre de su sesión.
            s.blocked = true;
            s.send({'t': 'explore-error',
              'msg': 'PIN bloqueado tras 5 intentos. Vuelve a intentarlo más tarde.'});
            Future<void>.delayed(const Duration(milliseconds: 400),
                () => _hostRemoveGuest(s.cid));
          }
        }
        break;
      case 'explore-list':
        if (!s.pinOk) {
          s.send({'t': 'explore-error', 'msg': 'PIN requerido'});
          return;
        }
        await _hostList(s, (msg['root'] as num?)?.toInt() ?? -1, '${msg['rel'] ?? ''}');
        break;
      case 'explore-thumb':
        if (!s.pinOk) return;
        final tRoot = (msg['root'] as num?)?.toInt() ?? -1;
        final tRel = '${msg['rel'] ?? ''}';
        final tTarget = await _confinedReal(tRoot, tRel);
        String? b64;
        var dur = -1;
        if (tTarget != null && await File(tTarget).exists()) {
          try {
            final bytes = await Native.thumbnail(tTarget);
            if (bytes != null && bytes.isNotEmpty) b64 = base64Encode(bytes);
          } catch (_) {}
          try {
            dur = await Native.mediaDuration(tTarget);
          } catch (_) {}
        }
        s.send({'t': 'explore-thumb-result', 'root': tRoot, 'rel': tRel,
          'b64': b64, 'dur': dur});
        break;
      case 'explore-get':
        if (!s.pinOk) return;
        if (s.sending) {
          s.send({'t': 'explore-error', 'msg': 'Ya hay una descarga en curso'});
          return;
        }
        final target = await _confinedReal((msg['root'] as num?)?.toInt() ?? -1, '${msg['rel'] ?? ''}');
        if (target != null && await File(target).exists()) {
          await _sendFileToGuest(s, target);
        } else {
          s.send({'t': 'explore-error', 'msg': 'Archivo no encontrado'});
        }
        break;
      case 'explore-delete':
        if (!s.pinOk || !node.exploreWrite) return;
        final target = await _confinedReal((msg['root'] as num?)?.toInt() ?? -1, '${msg['rel'] ?? ''}');
        if (target != null && '${msg['rel']}'.isNotEmpty) {
          try { await deleteEntity(target); } catch (_) {}
          await _hostList(s, (msg['root'] as num).toInt(), '${msg['parent'] ?? ''}');
        }
        break;
      case 'explore-put':
        if (!s.pinOk || !node.exploreWrite) return;
        s.putDir = await _confinedReal((msg['root'] as num?)?.toInt() ?? -1, '${msg['rel'] ?? ''}');
        break;
      case 'explore-range':
        unawaited(_serveRange(s, msg));
        break;
      case 'range-ack':
        final idRaw = msg['id'];
        final id = idRaw is num ? idRaw.toInt() : int.tryParse('$idRaw') ?? -1;
        final task = s.ranges[id];
        if (task != null) {
          final acked = rangeAckedBytes(
              received: (msg['received'] as num?)?.toInt() ?? 0,
              startOffset: task.startOffset,
              sentBytes: task.sent);
          if (acked > task.acked) task.acked = acked;
        }
        break;
      case 'file-meta':
        if (!s.pinOk || !node.exploreWrite || s.receiving) return;
        s.recvName = _base('${msg['name'] ?? 'archivo'}');
        s.recvTotal = (msg['size'] as num?)?.toInt() ?? 0;
        s.recvDone = 0;
        s.recvAcked = 0;
        s.receiving = true;
        s.recvDestPath = await _uniqueDest(s.putDir ?? kDownloadsDir, s.recvName!);
        s.sink = File('${s.recvDestPath!}.part').openWrite();
        _st('Recibiendo ${s.recvName} de un invitado…');
        s.send({'t': 'ready'});
        break;
      case 'ready':
        if (s.readyWait != null && !s.readyWait!.isCompleted) {
          s.readyWait!.complete();
        }
        break;
      case 'ack':
        final r = (msg['received'] as num?)?.toInt() ?? 0;
        if (r > s.acked) s.acked = r;
        break;
      case 'file-done':
        await s.sink?.flush();
        await s.sink?.close();
        s.sink = null;
        s.receiving = false;
        s.putDir = null;
        if (s.recvDestPath != null) {
          final part = File('${s.recvDestPath!}.part');
          final got = await part.exists() ? await part.length() : 0;
          if (got == s.recvTotal) {
            await part.rename(s.recvDestPath!);
            _st('Archivo recibido en la carpeta compartida.');
          } else {
            try {
              await part.delete();
            } catch (_) {}
            try {
              await File(s.recvDestPath!).delete();
            } catch (_) {}
            _st('Archivo incompleto de un invitado: llegaron '
                '${fmtSize(got)} de ${fmtSize(s.recvTotal)}.');
          }
          s.recvDestPath = null;
        }
        break;
    }
  }

  // ---------------- Invitado app (v2.0.22) ----------------

  Future<RTCPeerConnection> _ensureGuestPc() async {
    if (_pc != null) return _pc!;
    final ice = await _iceServers();
    final pc = await createPeerConnection({'iceServers': ice, 'sdpSemantics': 'unified-plan'});
    pc.onIceCandidate = (c) {
      if (c.candidate == null || c.candidate!.isEmpty) return;
      _signal({
        'type': 'ice',
        if (!_legacyHost && _hostCid != null) 'to': _hostCid,
        'candidate': {'candidate': c.candidate, 'sdpMid': c.sdpMid, 'sdpMLineIndex': c.sdpMLineIndex}
      });
    };
    pc.onDataChannel = (ch) {
      // 'media' es para el streaming del navegador; la app explora
      // por 'explorar' como siempre.
      if ((ch.label ?? 'explorar') == 'media') {
        _dcMedia = ch;
        ch.onMessage = (_) {};
      } else {
        _setupGuestChannel(ch);
      }
    };
    pc.onConnectionState = (s) {
      if (s == RTCPeerConnectionState.RTCPeerConnectionStateFailed) {
        _st('La conexión falló: la red bloquea el directo y el relay no respondió. Prueba en la misma WiFi.');
      }
    };
    _pc = pc;
    return pc;
  }

  void _setupGuestChannel(RTCDataChannel ch) {
    _dc = ch;
    ch.onDataChannelState = (s) {
      final open = s == RTCDataChannelState.RTCDataChannelOpen;
      if (mounted) setState(() => connected = open);
      if (open) {
        _detectRoute(_pc);
        _st('¡Conectados!');
        _send({'t': 'hello', 'client': 'app'});
        _send({'t': 'explore-pin', 'pin': pinCtrl.text.trim()});
      }
    };
    ch.onMessage = _onGuestMsg;
  }

  // v2.0.23: los mensajes llegan ya parseados, igual por
  // sondeo (jerezflix) que por WebSocket (Cloudflare). El relay
  // dirigido to/from funciona igual en ambos transportes.
  Future<void> _onSignal(Map<String, dynamic> msg) async {
    switch (msg['type']) {
      case 'joined':
        _myCid = '${msg['cid'] ?? _myCid}';
        final peers = (msg['peers'] as List? ?? [])
            .map((e) => Map<String, dynamic>.from(e as Map))
            .toList();
        if (widget.host) {
          for (final p in peers) {
            if (p['cid'] != _myCid && p['role'] != 'host') {
              unawaited(_hostAddGuest('${p['cid'] ?? ''}'));
            }
          }
        } else {
          for (final p in peers) {
            if (p['role'] == 'host') _hostCid = '${p['cid']}';
          }
          _st('En la sala; esperando al anfitrión…');
        }
        break;
      case 'peer-joined':
        final cid = '${msg['cid'] ?? ''}';
        if (widget.host) {
          // Invitado viejo v2.0.21: puede no mandar role; se le
          // atiende igual (oferta con 'to', respuesta sin 'to').
          unawaited(_hostAddGuest(cid));
        } else if (msg['role'] == 'host') {
          _hostCid = cid;
        }
        break;
      case 'peer-left':
        final cid = '${msg['cid'] ?? ''}';
        if (widget.host) {
          unawaited(_hostRemoveGuest(cid));
        } else if (_hostCid == null || cid == _hostCid) {
          if (mounted) setState(() => connected = false);
          _st('El anfitrión ha salido.');
        }
        break;
      case 'peer-closing':
        // Cierre total del otro lado: como peer-left.
        final cid = '${msg['cid'] ?? msg['from'] ?? ''}';
        if (widget.host) {
          unawaited(_hostRemoveGuest(cid));
        } else if (_hostCid == null || cid == _hostCid) {
          if (mounted) setState(() => connected = false);
          _st('El anfitrión ha cerrado la sala.');
        }
        break;
      case 'room-expired':
        if (mounted) setState(() => connected = false);
        _st(widget.host
            ? 'La sala ha caducado. Vuelve a entrar para crear otra.'
            : 'La sala ha caducado. Pide un enlace o código nuevo.');
        break;
      case 'pong':
        break;
      case 'offer':
        if (widget.host) return;
        final from = msg['from'];
        if (from is String && from.isNotEmpty) {
          _hostCid = from;
          _legacyHost = false;
        } else {
          // Anfitrión viejo: oferta sin 'from'; se responde sin
          // 'to', como hasta ahora.
          _legacyHost = true;
        }
        final pc = await _ensureGuestPc();
        final sdp = msg['sdp'] as Map<String, dynamic>;
        await pc.setRemoteDescription(RTCSessionDescription(sdp['sdp'] as String?, sdp['type'] as String?));
        _remoteSet = true;
        await _flushGuestIce();
        final answer = await pc.createAnswer();
        await pc.setLocalDescription(answer);
        _signal({
          'type': 'answer',
          if (!_legacyHost && _hostCid != null) 'to': _hostCid,
          'sdp': {'type': answer.type, 'sdp': answer.sdp}
        });
        break;
      case 'answer':
        if (!widget.host) return;
        final s = _sessionForSignal(msg);
        if (s?.pc == null) return;
        final sdp = msg['sdp'] as Map<String, dynamic>;
        await s!.pc!.setRemoteDescription(RTCSessionDescription(sdp['sdp'] as String?, sdp['type'] as String?));
        s.remoteSet = true;
        for (final c in s.pendingIce) {
          try { await s.pc!.addCandidate(c); } catch (_) {}
        }
        s.pendingIce.clear();
        break;
      case 'ice':
        final c = msg['candidate'] as Map<String, dynamic>?;
        if (c == null) return;
        final cand = RTCIceCandidate(c['candidate'] as String?, c['sdpMid'] as String?, (c['sdpMLineIndex'] as num?)?.toInt());
        if (widget.host) {
          final s = _sessionForSignal(msg);
          if (s == null) return;
          if (s.pc == null || !s.remoteSet) {
            s.pendingIce.add(cand);
          } else {
            try { await s.pc!.addCandidate(cand); } catch (_) {}
          }
        } else if (_pc == null || !_remoteSet) {
          _pendingIce.add(cand);
        } else {
          try { await _pc!.addCandidate(cand); } catch (_) {}
        }
        break;
    }
  }

  Future<void> _flushGuestIce() async {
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

  /// Invitado: subir un archivo a la carpeta remota (escritura).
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

  Future<void> _onGuestMsg(RTCDataChannelMessage message) async {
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
      case 'hello-ok':
        remoteWrite = msg['write'] == true;
        break;
      case 'explore-pin-result':
        if (msg['ok'] == true) { pinOk = true; _st('PIN correcto. Explorando…'); }
        else { _st('PIN incorrecto. Escríbelo y vuelve a conectar.'); }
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
      case 'explore-thumb-result':
        final key = '${msg['root']}|${msg['rel']}';
        _thumbPending.remove(key);
        final b64 = msg['b64'] as String?;
        _thumbs[key] = (b64 == null || b64.isEmpty)
            ? null
            : base64Decode(b64);
        final d = (msg['dur'] as num?)?.toInt() ?? -1;
        if (d > 0) _durs[key] = d;
        if (mounted) setState(() {});
        break;
      case 'file-meta':
        _recvName = _base('${msg['name'] ?? 'archivo'}');
        _recvTotal = (msg['size'] as num?)?.toInt() ?? 0;
        _recvDone = 0;
        _acked = 0;
        _recvDestPath = await _uniqueDest(kDownloadsDir, _recvName!);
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
        if (_recvDestPath != null) {
          final part = File('${_recvDestPath!}.part');
          final got = await part.exists() ? await part.length() : 0;
          if (got == _recvTotal) {
            await part.rename(_recvDestPath!);
            _st('Descargado $_recvName en Descargas/MauriExplorerAr');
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
        _send({'t': 'explore-list', 'root': rootIdx, 'rel': rel});
        break;
    }
  }

  String _guestKind(Map<String, dynamic> e) {
    if (e['dir'] == true) return 'folder';
    final name = '${e['name']}';
    final ext = name.contains('.') ? name.split('.').last.toLowerCase() : '';
    if (imageExts.contains(ext)) return 'image';
    if (videoExts.contains(ext)) return 'video';
    if (audioExts.contains(ext)) return 'audio';
    if (ext == 'pdf') return 'pdf';
    if (ext == 'apk') return 'apk';
    if (const {'doc','docx','xls','xlsx','ppt','pptx','odt','ods','odp','epub'}.contains(ext)) return 'doc';
    return 'file';
  }

  String _guestInfo(Map<String, dynamic> e) {
    if (e['dir'] == true) return 'Carpeta';
    final childRel = rel.isEmpty ? '${e['name']}' : '$rel/${e['name']}';
    final dur = _durs['$rootIdx|$childRel'];
    final size = fmtSize((e['size'] as num?)?.toInt() ?? 0);
    return dur != null && dur > 0
        ? '$size · ${LocalNode.instance._fmtDur(dur)}'
        : size;
  }

  /// Miniatura remota (v2.0.20): pide al anfitrión la vista previa
  /// del archivo para saber qué es antes de descargarlo.
  Widget _guestThumb(Map<String, dynamic> e) {
    final kind = _guestKind(e);
    Widget fallback() => Icon(
        kind == 'folder'
            ? Icons.folder
            : kind == 'video'
                ? Icons.movie
                : kind == 'image'
                    ? Icons.image
                    : kind == 'audio'
                        ? Icons.music_note
                        : kind == 'pdf'
                            ? Icons.picture_as_pdf
                            : Icons.insert_drive_file,
        color: kind == 'folder' ? kFolder : kCyan,
        size: 36);
    if (kind == 'folder' || rootIdx < 0) return fallback();
    final childRel = rel.isEmpty ? '${e['name']}' : '$rel/${e['name']}';
    final key = '$rootIdx|$childRel';
    if (LocalNode._thumbKinds.contains(kind)) _requestThumb(key, childRel);
    final bytes = _thumbs[key];
    if (bytes == null || bytes.isEmpty) return fallback();
    return Stack(children: [
      ClipRRect(
        borderRadius: BorderRadius.circular(8),
        child: Image.memory(bytes,
            width: 52, height: 52, fit: BoxFit.cover,
            errorBuilder: (_, __, ___) => fallback()),
      ),
      if (kind == 'video')
        const Positioned(
          right: 2, bottom: 2,
          child: Icon(Icons.play_circle_fill, color: Colors.white, size: 16),
        ),
    ]);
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
        if (routeLabel.isNotEmpty)
          Text('Ruta: $routeLabel',
              style: const TextStyle(color: kCyan, fontWeight: FontWeight.w700)),
        const Text('Si tu operadora bloquea una ruta, la app cambia sola a otra.',
            style: TextStyle(color: Colors.white54, fontSize: 12)),
        if (route.isNotEmpty) Text(route, style: const TextStyle(color: kCyan)),
        const SizedBox(height: 12),
        if (widget.host) ...[
          if (code != null) ...[
            Text('Invitados conectados: $_guestCount de 4',
                style: const TextStyle(
                    fontSize: 16, fontWeight: FontWeight.w800, color: kGreen)),
            const Text(
                'Pueden entrar a la vez desde el navegador y desde la app.',
                style: TextStyle(color: Colors.white70, fontSize: 12)),
            const SizedBox(height: 14),
            const Text('Enlace web — explorar desde cualquier red',
                style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800)),
            const Text(
                'Quien lo abra en su navegador podrá explorar tus carpetas '
                'compartidas aunque esté fuera de tu WiFi (con tu PIN si pusiste uno).',
                style: TextStyle(color: Colors.white70, fontSize: 12)),
            const SizedBox(height: 8),
            SelectableText(_webLink,
                style: const TextStyle(
                    color: kCyan, fontWeight: FontWeight.w700, fontSize: 15)),
            const SizedBox(height: 10),
            Center(child: Container(color: Colors.white, padding: const EdgeInsets.all(10),
                child: QrImageView(data: _webLink, size: 200))),
            const Center(child: Text('QR del enlace web: escanéalo con la cámara y se abre en el navegador',
                textAlign: TextAlign.center,
                style: TextStyle(color: Colors.white70, fontSize: 12))),
            const SizedBox(height: 10),
            CopyShareButtons(
              copyText: _webLink,
              copiedMessage: 'Enlace web copiado',
              shareText: 'Explora las carpetas compartidas de mi '
                  'MauriExplorerAr desde fuera de casa: abre este enlace en '
                  'cualquier navegador, estés en la red que estés: $_webLink\n\n'
                  'También puedes entrar con la app (Red > Servidor para '
                  'explorar > Explorar otro dispositivo por internet) con '
                  'el código $code.'
                  '${node.explorePin.isEmpty ? '' : ' Te pedirá el PIN que te dé.'}',
            ),
            const SizedBox(height: 18),
            const Divider(),
            Text('Código para la app: $code', style: const TextStyle(fontSize: 24, fontWeight: FontWeight.w900, color: kCyan)),
            const SizedBox(height: 10),
            Center(child: Container(color: Colors.white, padding: const EdgeInsets.all(10),
                child: QrImageView(data: code!, size: 150))),
            const Center(child: Text('QR solo con el código, para entrar desde la app MauriExplorerAr',
                textAlign: TextAlign.center,
                style: TextStyle(color: Colors.white70, fontSize: 12))),
            const SizedBox(height: 10),
            CopyShareButtons(
              copyText: code!,
              copiedMessage: 'Código copiado',
              shareText: 'Explora las carpetas compartidas de mi '
                  'MauriExplorerAr por internet: abre Red > Servidor para '
                  'explorar > Explorar otro dispositivo por internet y '
                  'mete este código: $code\n\n'
                  'O abre este enlace en cualquier navegador, estés en la '
                  'red que estés: $_webLink',
            ),
            const SizedBox(height: 10),
          ],
          Text(node.sharedFolders.isEmpty
              ? 'Ojo: no tienes carpetas compartidas; los invitados no verán nada. Añádelas en «Servidor para explorar».'
              : 'Solo se podrán explorar estas carpetas: ${node.sharedFolders.map(_base).join(', ')}'
                  '${node.exploreWrite ? ' (con escritura)' : ' (solo lectura)'}'
                  '${node.explorePin.isEmpty ? '' : ' · con PIN'}'),
        ] else ...[
          TextField(controller: codeCtrl, textCapitalization: TextCapitalization.characters,
              decoration: const InputDecoration(labelText: 'Código o enlace de la sala', border: OutlineInputBorder())),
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
                  _guestThumb(e),
                  const SizedBox(width: 12),
                  Expanded(
                      child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                        Text('${e['name']}',
                            maxLines: 1, overflow: TextOverflow.ellipsis),
                        Text(
                            _guestInfo(e),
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
