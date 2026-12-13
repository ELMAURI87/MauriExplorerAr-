// Prueba de protocolo v2.0.23: PollSignaling contra un mock en
// memoria del servidor de sondeo de pasa.jerezflix.com (misma
// spec que el PHP y que test/mock_poll_server.js). Ejercita:
// join host + 2 guests, relay dirigido offer/answer con to/from
// (el otro invitado no recibe la oferta ajena), broadcast de
// peer-closing, peer-left al salir, ping/pong, reunión tras 401
// y sala caducada. También signalShowsHost y parseSharedInput.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mauriexplorer/data/poll_signaling.dart';
import 'package:mauriexplorer/ui/network.dart';

// ---------------- Mock del servidor de sondeo ----------------

class _Peer {
  final String role;
  String token;
  final List<Map<String, dynamic>> queue = [];
  Completer<void>? waiter;
  _Peer(this.role, this.token);
}

class _Room {
  final Map<String, _Peer> peers = {};
  int seq = 0;
}

class MockPollServer {
  HttpServer? _server;
  final Map<String, _Room> rooms = {};
  int _tokenN = 0;

  String get base => 'http://127.0.0.1:${_server!.port}';

  Future<void> start() async {
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server!.listen(_handle);
  }

  Future<void> stop() async {
    await _server?.close(force: true);
  }

  void invalidateToken(String code, String cid) {
    rooms[code]?.peers[cid]?.token = 'invalidado';
  }

  void expireRoom(String code) => rooms.remove(code);

  void _json(HttpRequest req, int status, Object body) {
    req.response
      ..statusCode = status
      ..headers.contentType = ContentType.json
      ..write(jsonEncode(body));
    req.response.close();
  }

  Future<Map<String, dynamic>> _body(HttpRequest req) async {
    final text = await utf8.decoder.bind(req).join();
    if (text.isEmpty) return {};
    return jsonDecode(text) as Map<String, dynamic>;
  }

  List<Map<String, dynamic>> _peerList(_Room room) => [
        for (final e in room.peers.entries)
          {'cid': e.key, 'role': e.value.role}
      ];

  void _deliver(_Room room, String from, Map<String, dynamic> msg) {
    final directed =
        (msg['to'] != null && msg['type'] != 'peer-closing')
            ? '${msg['to']}'
            : null;
    for (final e in room.peers.entries) {
      if (e.key == from) continue;
      if (directed != null && e.key != directed) continue;
      e.value.queue.add({...msg, 'from': from, '_seq': ++room.seq});
      final w = e.value.waiter;
      e.value.waiter = null;
      w?.complete();
    }
  }

  Future<void> _handle(HttpRequest req) async {
    final path = req.uri.path;
    if (req.method == 'GET' && path == '/api/health') {
      return _json(req, 200, {'ok': true, 'app': 'PasaArchivos', 'poll': true});
    }
    if (req.method == 'POST' && path == '/api/rooms') {
      await _body(req);
      final code = 'T${rooms.length}EST1';
      rooms[code] = _Room();
      return _json(req, 200, {'code': code});
    }
    if (req.method == 'GET' && path == '/api/ice') {
      return _json(req, 200, {
        'iceServers': [
          {'urls': ['stun:stun.cloudflare.com:3478']}
        ],
        'turn': false,
        'turnStatus': 'mock'
      });
    }
    final m = RegExp(r'^/api/rooms/([^/]+)/(join|send|poll|leave)$')
        .firstMatch(path);
    if (m == null) return _json(req, 404, {'error': 'not found'});
    final code = Uri.decodeComponent(m.group(1)!);
    final action = m.group(2)!;
    final room = rooms[code];
    if (room == null) return _json(req, 410, {'error': 'room expired'});

    if (action == 'join') {
      final body = await _body(req);
      final cid = '${body['cid'] ?? ''}';
      final role = body['role'] == 'host' ? 'host' : 'guest';
      final existing = room.peers[cid];
      if (existing == null) {
        final hosts = room.peers.values.where((p) => p.role == 'host').length;
        final guests = room.peers.values.where((p) => p.role != 'host').length;
        if (role == 'host' && hosts >= 1) {
          return _json(req, 409, {'error': 'host already present'});
        }
        if (role != 'host' && guests >= 4) {
          return _json(req, 409, {'error': 'room full'});
        }
        room.peers[cid] = _Peer(role, 'tok${++_tokenN}');
        _deliver(room, cid, {'type': 'peer-joined', 'cid': cid, 'role': role});
      } else {
        existing.token = 'tok${++_tokenN}';
      }
      final p = room.peers[cid]!;
      return _json(req, 200, {
        'type': 'joined',
        'cid': cid,
        'role': p.role,
        'peers': _peerList(room),
        'peersCount': room.peers.length,
        'first': room.peers.length == 1,
        'rejoined': existing != null,
        'token': p.token,
        'seq': room.seq,
      });
    }

    final body = action == 'poll' ? <String, dynamic>{} : await _body(req);
    final cid = action == 'poll'
        ? req.uri.queryParameters['cid'] ?? ''
        : '${body['cid'] ?? ''}';
    final token = action == 'poll'
        ? req.uri.queryParameters['token'] ?? ''
        : '${body['token'] ?? ''}';
    final peer = room.peers[cid];
    if (peer == null || peer.token != token) {
      return _json(req, 401, {'error': 'bad token'});
    }

    if (action == 'send') {
      final msg = Map<String, dynamic>.from(body['msg'] as Map? ?? {});
      if (msg['type'] == 'ping') return _json(req, 200, {'type': 'pong'});
      _deliver(room, cid, msg);
      return _json(req, 200, {'ok': true});
    }
    if (action == 'leave') {
      room.peers.remove(cid);
      _deliver(room, cid, {'type': 'peer-left', 'cid': cid});
      if (room.peers.isEmpty) rooms.remove(code);
      return _json(req, 200, {'ok': true});
    }
    // poll: long-poll corto (300 ms) para que la prueba sea rápida.
    final since = int.tryParse(req.uri.queryParameters['since'] ?? '0') ?? 0;
    List<Map<String, dynamic>> collect() =>
        peer.queue.where((x) => (x['_seq'] as int) > since).toList();
    var msgs = collect();
    if (msgs.isEmpty) {
      peer.waiter = Completer<void>();
      await peer.waiter!.future
          .timeout(const Duration(milliseconds: 300), onTimeout: () {});
      peer.waiter = null;
      msgs = collect();
    }
    final next = msgs.isEmpty ? since : msgs.last['_seq'] as int;
    peer.queue.removeWhere((x) => (x['_seq'] as int) <= next);
    return _json(req, 200,
        {'messages': msgs, 'next': next, 'peers': _peerList(room)});
  }
}

// ---------------- Ayudas de prueba ----------------

class Collector {
  final List<Map<String, dynamic>> msgs = [];
  final List<Object> errors = [];
  late final StreamSubscription<Map<String, dynamic>> sub;
  Collector(Stream<Map<String, dynamic>> stream) {
    sub = stream.listen(msgs.add, onError: errors.add);
  }

  Future<Map<String, dynamic>> waitFor(
      bool Function(Map<String, dynamic>) test, String what) async {
    final deadline = DateTime.now().add(const Duration(seconds: 8));
    while (DateTime.now().isBefore(deadline)) {
      for (final m in msgs) {
        if (test(m)) return m;
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    throw TestFailure('no llegó $what; recibidos: $msgs errores: $errors');
  }

  bool has(bool Function(Map<String, dynamic>) test) => msgs.any(test);
}

Future<String> createRoom(String base) async {
  final client = HttpClient();
  try {
    final req = await client.postUrl(Uri.parse('$base/api/rooms'));
    final resp = await req.close();
    final body = await utf8.decoder.bind(resp).join();
    return (jsonDecode(body) as Map<String, dynamic>)['code'] as String;
  } finally {
    client.close(force: true);
  }
}

void main() {
  group('signalShowsHost', () {
    test('joined con host en peers', () {
      expect(
          signalShowsHost({
            'type': 'joined',
            'peers': [
              {'cid': 'a', 'role': 'host'}
            ]
          }),
          isTrue);
      expect(
          signalShowsHost({
            'type': 'joined',
            'peers': [
              {'cid': 'a', 'role': 'guest'}
            ]
          }),
          isFalse);
    });
    test('joined con conteo (WebSocket viejo) y offer', () {
      expect(signalShowsHost({'type': 'joined', 'peers': 2}), isTrue);
      expect(signalShowsHost({'type': 'joined', 'peersCount': 1}), isFalse);
      expect(signalShowsHost({'type': 'offer'}), isTrue);
      expect(
          signalShowsHost({'type': 'peer-joined', 'role': 'guest'}), isFalse);
      expect(signalShowsHost({'type': 'peer-joined', 'role': 'host'}), isTrue);
      expect(signalShowsHost({'type': 'peer-joined'}), isTrue);
    });
  });

  group('PasaRoutes.parseSharedInput', () {
    test('enlace web de jerezflix trae código y ruta poll', () {
      final p = PasaRoutes.parseSharedInput(
          'https://pasa.jerezflix.com/explorar.html#c=ABC123');
      expect(p.code, 'ABC123');
      expect(p.route?.base, 'https://pasa.jerezflix.com');
      expect(p.route?.kind, RouteKind.poll);
    });
    test('enlace Cloudflare y código suelto', () {
      final p = PasaRoutes.parseSharedInput(
          'https://mauri-archivos.pages.dev/#XYZ789');
      expect(p.code, 'XYZ789');
      expect(p.route?.kind, RouteKind.ws);
      final bare = PasaRoutes.parseSharedInput(' abc123 ');
      expect(bare.code, 'ABC123');
      expect(bare.route, isNull);
    });
    test('jerezflix es la primera ruta y es poll', () {
      expect(PasaRoutes.routes.first.base, 'https://pasa.jerezflix.com');
      expect(PasaRoutes.routes.first.kind, RouteKind.poll);
      expect(PasaRoutes.routes.skip(1).every((r) => r.kind == RouteKind.ws),
          isTrue);
      expect(PasaRoutes.displayLabelFor('https://pasa.jerezflix.com'),
          'jerezflix (sondeo)');
    });
  });

  group('PollSignaling contra el mock', () {
    late MockPollServer server;
    late String code;
    late PollSignaling host;
    late Collector hostMsgs;

    setUp(() async {
      server = MockPollServer();
      await server.start();
      code = await createRoom(server.base);
      host = PollSignaling(
          base: server.base, code: code, cid: 'HOST1', role: 'host');
      hostMsgs = Collector(host.messages);
      await host.connect();
    });

    tearDown(() async {
      await host.close();
      await server.stop();
    });

    test('join host: joined con token/seq y first', () async {
      final joined = await hostMsgs.waitFor(
          (m) => m['type'] == 'joined', 'joined del host');
      expect(joined['cid'], 'HOST1');
      expect(joined['role'], 'host');
      expect(joined['first'], isTrue);
      expect('${joined['token']}', isNotEmpty);
    });

    test('host + 2 guests: relay dirigido y broadcast', () async {
      final g1 = PollSignaling(
          base: server.base, code: code, cid: 'GUEST1', role: 'guest');
      final g1Msgs = Collector(g1.messages);
      await g1.connect();
      final g1Joined =
          await g1Msgs.waitFor((m) => m['type'] == 'joined', 'joined g1');
      expect(signalShowsHost(g1Joined), isTrue,
          reason: 'el invitado ve al anfitrión en joined');

      final g2 = PollSignaling(
          base: server.base, code: code, cid: 'GUEST2', role: 'guest');
      final g2Msgs = Collector(g2.messages);
      await g2.connect();
      await g2Msgs.waitFor((m) => m['type'] == 'joined', 'joined g2');

      // El host ve a ambos invitados.
      await hostMsgs.waitFor(
          (m) => m['type'] == 'peer-joined' && m['cid'] == 'GUEST1',
          'peer-joined GUEST1');
      await hostMsgs.waitFor(
          (m) => m['type'] == 'peer-joined' && m['cid'] == 'GUEST2',
          'peer-joined GUEST2');

      // Oferta dirigida solo a GUEST1: GUEST2 no la recibe.
      await host.send({
        'type': 'offer',
        'to': 'GUEST1',
        'sdp': {'type': 'offer', 'sdp': 'v=0 fake'}
      });
      final offer =
          await g1Msgs.waitFor((m) => m['type'] == 'offer', 'offer g1');
      expect(offer['from'], 'HOST1');
      expect(offer.containsKey('_seq'), isFalse,
          reason: '_seq es interno del sondeo y no se entrega');
      await Future<void>.delayed(const Duration(milliseconds: 400));
      expect(g2Msgs.has((m) => m['type'] == 'offer'), isFalse,
          reason: 'la oferta dirigida no llega al otro invitado');

      // Respuesta dirigida de GUEST1 al host.
      await g1.send({
        'type': 'answer',
        'to': 'HOST1',
        'sdp': {'type': 'answer', 'sdp': 'v=0 fake'}
      });
      final answer =
          await hostMsgs.waitFor((m) => m['type'] == 'answer', 'answer');
      expect(answer['from'], 'GUEST1');

      // ICE sin 'to': broadcast a los demás.
      await host.send({
        'type': 'ice',
        'candidate': {'candidate': 'c1', 'sdpMid': '0', 'sdpMLineIndex': 0}
      });
      await g1Msgs.waitFor((m) => m['type'] == 'ice', 'ice g1');
      await g2Msgs.waitFor((m) => m['type'] == 'ice', 'ice g2');

      // peer-closing va a todos aunque lleve 'to'.
      await host.send({'type': 'peer-closing', 'to': 'GUEST1'});
      await g1Msgs.waitFor((m) => m['type'] == 'peer-closing', 'closing g1');
      await g2Msgs.waitFor((m) => m['type'] == 'peer-closing', 'closing g2');

      // ping -> pong local.
      await g1.send({'type': 'ping'});
      await g1Msgs.waitFor((m) => m['type'] == 'pong', 'pong');

      // Salida ordenada: peer-left a los demás.
      await g2.close();
      final left = await hostMsgs.waitFor(
          (m) => m['type'] == 'peer-left' && m['cid'] == 'GUEST2',
          'peer-left GUEST2');
      expect(left['cid'], 'GUEST2');
      await g1.close();
    });

    test('segundo host rechazado (409) y sala inexistente (410)', () async {
      final dup = PollSignaling(
          base: server.base, code: code, cid: 'HOST2', role: 'host');
      await expectLater(
          dup.connect(),
          throwsA(isA<PollJoinException>()
              .having((e) => e.conflict, 'conflict', isTrue)));
      final ghost = PollSignaling(
          base: server.base, code: 'NOPE99', cid: 'G9', role: 'guest');
      await expectLater(
          ghost.connect(),
          throwsA(isA<PollJoinException>()
              .having((e) => e.expired, 'expired', isTrue)));
    });

    test('reunión tras 401 con el mismo cid sigue recibiendo', () async {
      final g1 = PollSignaling(
          base: server.base, code: code, cid: 'GUEST1', role: 'guest');
      final g1Msgs = Collector(g1.messages);
      await g1.connect();
      await g1Msgs.waitFor((m) => m['type'] == 'joined', 'joined g1');
      final before = g1Msgs.msgs.length;
      server.invalidateToken(code, 'GUEST1');
      // El siguiente poll da 401: PollSignaling se reúne solo y
      // entrega un nuevo joined.
      await g1Msgs.waitFor(
          (m) => m['type'] == 'joined' && m['rejoined'] == true,
          'joined de reunión');
      expect(g1Msgs.msgs.length, greaterThan(before));
      await host.send({
        'type': 'offer',
        'to': 'GUEST1',
        'sdp': {'type': 'offer', 'sdp': 'v=0'}
      });
      await g1Msgs.waitFor((m) => m['type'] == 'offer', 'offer tras reunión');
      await g1.close();
    });

    test('sala caducada entrega room-expired', () async {
      server.expireRoom(code);
      await hostMsgs.waitFor(
          (m) => m['type'] == 'room-expired', 'room-expired');
    });
  });
}
