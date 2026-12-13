// MauriExplorerAr — señalización por sondeo HTTPS (v2.0.23).
//
// Ruta principal de señalización: https://pasa.jerezflix.com
// (hosting ServerByt de Mauricio, PHP). Las operadoras españolas
// bloquean por IP rangos de Cloudflare en ventana de partido, así
// que Cloudflare queda de reserva y la señalización principal va
// por sondeo (long-poll) HTTPS, que no necesita WebSocket ni
// puertos especiales: funciona en hosting compartido.
//
// Protocolo (el servidor PHP lo implementa contra esta spec):
// - GET  /api/health -> {"ok":true,"app":"PasaArchivos","poll":true}
// - POST /api/rooms -> {"code":"ABC123"}
// - GET  /api/ice -> {iceServers, turn, turnStatus} (igual que el Worker)
// - POST /api/rooms/{code}/join {"cid","role"} -> joined con token y seq
// - POST /api/rooms/{code}/send {"cid","token","msg"} -> {"ok":true}
//        (ping -> {"type":"pong"}; el servidor añade from=cid y, si
//        msg.to viene y type != peer-closing, entrega solo a ese cid)
// - GET  /api/rooms/{code}/poll?cid&token&since=N -> long-poll 15 s
//        {"messages":[{...,"_seq":n}],"next":N,"peers":[...]}
//        caducada -> {"expired":true,"messages":[{"type":"room-expired"}]}
// - POST /api/rooms/{code}/leave {"cid","token"} -> {"ok":true}
//
// Los mensajes entrantes son los mismos JSON que por WebSocket
// (peer-joined, offer, answer, ice, peer-left, peer-closing), así
// que los manejadores _onSignal de las pantallas no cambian.
// Creado por Mauricio Flores.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

/// Transporte de señalización común: mensajes ya parseados como
/// Map, envío de objetos y cierre. Lo implementan el WebSocket de
/// Cloudflare (reserva) y el sondeo de jerezflix (principal).
abstract class SignalingTransport {
  Stream<Map<String, dynamic>> get messages;
  String get cid;
  Future<void> send(Map<String, dynamic> msg);
  Future<void> close();
}

/// Error de unión a una sala por sondeo (409 duplicado/llena,
/// 410/404 caducada o inexistente en esa ruta).
class PollJoinException implements Exception {
  final int statusCode;
  final String message;
  const PollJoinException(this.statusCode, this.message);
  bool get expired => statusCode == 410 || statusCode == 404;
  bool get conflict => statusCode == 409;
  @override
  String toString() => 'PollJoinException($statusCode): $message';
}

/// WebSocket de Cloudflare envuelto con la misma interfaz que el
/// sondeo. Es el camino de siempre (v2.0.22 y anteriores): solo se
/// abstrae, no cambia su comportamiento.
class WsSignaling implements SignalingTransport {
  final WebSocket _ws;
  @override
  final String cid;
  // Sin broadcast: los mensajes que llegan antes de que la
  // pantalla escuche (p. ej. el 'joined') quedan en cola y se
  // entregan al suscribirse, sin perderse.
  final StreamController<Map<String, dynamic>> _ctrl =
      StreamController<Map<String, dynamic>>();
  bool _closed = false;

  WsSignaling._(this._ws, this.cid) {
    _ws.listen(
      (dynamic data) {
        try {
          final m = jsonDecode(data as String) as Map<String, dynamic>;
          if (!_ctrl.isClosed) _ctrl.add(m);
        } catch (_) {}
      },
      onError: (Object e) {
        if (!_ctrl.isClosed) _ctrl.addError(e);
      },
      onDone: () {
        if (!_ctrl.isClosed) _ctrl.close();
      },
    );
  }

  static Future<WsSignaling> connect(String wsUrl, String cid,
      {Duration timeout = const Duration(seconds: 6)}) async {
    final ws = await WebSocket.connect(wsUrl).timeout(timeout);
    return WsSignaling._(ws, cid);
  }

  @override
  Stream<Map<String, dynamic>> get messages => _ctrl.stream;

  @override
  Future<void> send(Map<String, dynamic> msg) async {
    if (_closed) return;
    try {
      _ws.add(jsonEncode(msg));
    } catch (_) {}
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    try {
      await _ws.close();
    } catch (_) {}
    if (!_ctrl.isClosed) await _ctrl.close();
  }
}

/// Señalización por sondeo HTTPS contra pasa.jerezflix.com (o
/// cualquier servidor que implemente el protocolo de arriba).
class PollSignaling implements SignalingTransport {
  final String base;
  final String code;
  @override
  final String cid;

  /// 'host' (crea la sala / servidor explorable) o 'guest'.
  final String role;

  // Sin broadcast: los mensajes que llegan antes de que la
  // pantalla escuche (p. ej. el 'joined') quedan en cola y se
  // entregan al suscribirse, sin perderse.
  final StreamController<Map<String, dynamic>> _ctrl =
      StreamController<Map<String, dynamic>>();

  HttpClient? _client;
  String _token = '';
  int _seq = 0;
  bool _closed = false;
  bool _expired = false;
  int _failStreak = 0;
  bool _errorEmitted = false;

  PollSignaling({
    required this.base,
    required this.code,
    required this.cid,
    required this.role,
  });

  @override
  Stream<Map<String, dynamic>> get messages => _ctrl.stream;

  HttpClient get _http => _client ??= HttpClient()
    ..connectionTimeout = const Duration(seconds: 5)
    ..idleTimeout = const Duration(seconds: 40);

  String get _roomPath => '$base/api/rooms/${Uri.encodeComponent(code)}';

  /// Une a la sala y arranca el bucle de sondeo. El mensaje
  /// 'joined' se entrega por [messages] como en el WebSocket.
  /// Lanza [PollJoinException] si la sala está llena/duplicada
  /// (409) o caducada/inexistente en esta ruta (410/404).
  Future<void> connect() async {
    final joined = await _join();
    _emit(joined);
    unawaited(_pollLoop());
  }

  Future<Map<String, dynamic>> _join() async {
    final res = await _request('POST', '$_roomPath/join',
        body: {'cid': cid, 'role': role},
        timeout: const Duration(seconds: 8));
    if (res.status == 409) {
      throw const PollJoinException(
          409, 'sala llena o anfitrión duplicado');
    }
    if (res.status == 410 || res.status == 404) {
      throw PollJoinException(res.status, 'sala caducada o inexistente');
    }
    if (res.status != 200 || res.json == null) {
      throw PollJoinException(res.status, 'respuesta inesperada al unirse');
    }
    final j = res.json!;
    _token = '${j['token'] ?? ''}';
    final joinedSeq = (j['seq'] as num?)?.toInt() ?? 0;
    // Primera unión: se parte del seq del servidor. Reunión (401):
    // se conserva el punto de lectura propio para no perder
    // mensajes, salvo que el servidor haya reiniciado su contador.
    _seq = _seq == 0 ? joinedSeq : min(_seq, joinedSeq);
    if (_token.isEmpty) {
      throw const PollJoinException(0, 'el servidor no dio token');
    }
    return j;
  }

  Future<void> _pollLoop() async {
    var backoffMs = 400;
    while (!_closed && !_expired) {
      try {
        final uri = Uri.parse('$_roomPath/poll').replace(queryParameters: {
          'cid': cid,
          'token': _token,
          'since': '$_seq',
        });
        final res = await _request('GET', uri.toString(),
            timeout: const Duration(seconds: 20));
        if (_closed) return;
        if (res.status == 401) {
          // Token inválido (p. ej. el servidor reinició): reunirse
          // con el mismo cid y seguir leyendo donde íbamos.
          final joined = await _join();
          _emit(joined);
          _failStreak = 0;
          backoffMs = 400;
          continue;
        }
        if (res.status == 410 || res.status == 404) {
          _expire();
          return;
        }
        if (res.status != 200 || res.json == null) {
          throw Exception('poll HTTP ${res.status}');
        }
        _failStreak = 0;
        _errorEmitted = false;
        backoffMs = 400;
        final j = res.json!;
        if (j['expired'] == true) {
          _expire();
          return;
        }
        final msgs = j['messages'];
        if (msgs is List) {
          for (final raw in msgs) {
            if (raw is! Map) continue;
            final m = Map<String, dynamic>.from(raw);
            final s = (m.remove('_seq') as num?)?.toInt();
            if (s != null && s > _seq) _seq = s;
            if (m['type'] == 'room-expired') {
              _emit(m);
              _expired = true;
              if (!_ctrl.isClosed) await _ctrl.close();
              return;
            }
            _emit(m);
          }
        }
        final next = (j['next'] as num?)?.toInt();
        if (next != null && next > _seq) _seq = next;
      } catch (e) {
        if (_closed) return;
        if (e is PollJoinException) {
          if (e.expired) {
            _expire();
            return;
          }
          if (e.conflict) {
            if (!_ctrl.isClosed) _ctrl.addError(e);
            return;
          }
        }
        _failStreak++;
        if (_failStreak >= 3 && !_errorEmitted && !_ctrl.isClosed) {
          _errorEmitted = true;
          _ctrl.addError('sondeo sin respuesta (reintentando)');
        }
        await Future<void>.delayed(Duration(milliseconds: backoffMs));
        backoffMs = min(backoffMs * 2, 5000);
      }
    }
  }

  void _expire() {
    if (_expired) return;
    _expired = true;
    _emit({'type': 'room-expired'});
    if (!_ctrl.isClosed) unawaited(_ctrl.close());
  }

  void _emit(Map<String, dynamic> m) {
    if (!_ctrl.isClosed) _ctrl.add(m);
  }

  @override
  Future<void> send(Map<String, dynamic> msg) async {
    if (_closed || _expired) return;
    Object? lastErr;
    for (var attempt = 0; attempt < 3; attempt++) {
      if (_closed) return;
      try {
        final res = await _request('POST', '$_roomPath/send',
            body: {'cid': cid, 'token': _token, 'msg': msg},
            timeout: const Duration(seconds: 8));
        if (res.status == 401) {
          final joined = await _join();
          _emit(joined);
          continue;
        }
        if (res.status == 410 || res.status == 404) {
          _expire();
          return;
        }
        if (res.status != 200) {
          throw Exception('send HTTP ${res.status}');
        }
        // El ping se responde en el cuerpo: {"type":"pong"}.
        if (res.json?['type'] == 'pong') _emit({'type': 'pong'});
        return;
      } catch (e) {
        lastErr = e;
        if (attempt < 2) {
          await Future<void>.delayed(
              Duration(milliseconds: 300 * (attempt + 1)));
        }
      }
    }
    if (lastErr != null && !_ctrl.isClosed) {
      _ctrl.addError('no se pudo enviar la señal: $lastErr');
    }
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    // Salida ordenada: el servidor avisa peer-left a los demás.
    if (_token.isNotEmpty && !_expired) {
      try {
        await _request('POST', '$_roomPath/leave',
            body: {'cid': cid, 'token': _token},
            timeout: const Duration(seconds: 2));
      } catch (_) {}
    }
    try {
      _client?.close(force: true);
    } catch (_) {}
    if (!_ctrl.isClosed) await _ctrl.close();
  }

  Future<({int status, Map<String, dynamic>? json})> _request(
      String method, String url,
      {Map<String, dynamic>? body,
      Duration timeout = const Duration(seconds: 8)}) async {
    final uri = Uri.parse(url);
    final req = method == 'POST'
        ? await _http.postUrl(uri).timeout(timeout)
        : await _http.getUrl(uri).timeout(timeout);
    if (body != null) {
      req.headers.contentType = ContentType.json;
      req.write(jsonEncode(body));
    }
    final resp = await req.close().timeout(timeout);
    final text =
        await resp.transform(utf8.decoder).join().timeout(timeout);
    Map<String, dynamic>? json;
    if (text.isNotEmpty) {
      try {
        final decoded = jsonDecode(text);
        if (decoded is Map<String, dynamic>) json = decoded;
      } catch (_) {}
    }
    return (status: resp.statusCode, json: json);
  }
}

/// ¿Este mensaje demuestra que el anfitrión está en la sala?
/// Sirve para el escaneo de rutas del invitado: si en 6 s no hay
/// anfitrión en una ruta, se sale y se prueba la siguiente.
bool signalShowsHost(Map<String, dynamic> msg) {
  switch (msg['type']) {
    case 'offer':
      return true;
    case 'peer-joined':
      // Con rol explícito solo cuenta el anfitrión; sin rol
      // (WebSocket viejo) el otro par de la sala es el anfitrión.
      final role = msg['role'];
      return role == null || role == 'host';
    case 'joined':
      final peers = msg['peers'];
      if (peers is List) {
        return peers.any((p) => p is Map && p['role'] == 'host');
      }
      final count = (msg['peersCount'] as num?)?.toInt() ??
          (peers as num?)?.toInt() ??
          0;
      return count >= 2;
    default:
      return false;
  }
}
