import 'dart:async' show FutureOr;
import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../domain/models.dart' as models;

// ─────────────────────────────────────────────────────────────────────────────
// MauriExplorerAr · Tema "explorador oscuro eléctrico"
// Fondo azul noche con partículas y venas de rayo sutiles, tarjetas cristal
// con borde cian, iconos esfera 3D y efecto eléctrico real (rayos/chispas
// animados con CustomPainter) al tocar y al recibir foco D-pad en TV.
// By Mauricio Flores
// ─────────────────────────────────────────────────────────────────────────────

// Paleta armonizada: base azul noche + cian/azul eléctricos. Los acentos por
// categoría mantienen una saturación acorde con el cian principal.
const kBg = Color(0xFF020B18); // azul noche (fondo)
const kBg2 = Color(0xFF041527); // azul noche elevado
const kCard = Color(0xFF07203C); // cristal oscuro
const kCard2 = Color(0xFF0B2E55); // cristal claro (degradado)
const kCyan = Color(0xFF00E5FF); // cian eléctrico
const kBlue = Color(0xFF2979FF); // azul eléctrico
const kGold = Color(0xFFFFB300); // ámbar (carpetas / foco clásico)
const kGreen = Color(0xFF00E676);
const kViolet = Color(0xFF9D6BFF);
const kPink = Color(0xFFFF4D7E);
const kRed = Color(0xFFFF5252);
const kOrange = Color(0xFFFF9100);
const kTeal = Color(0xFF1DE9B6);
const kFolder = Color(0xFF7FA845); // lima suave/apagado: SOLO carpetas, ningún archivo lo usa

ThemeData mauriTheme() => ThemeData.dark(useMaterial3: true).copyWith(
      scaffoldBackgroundColor: kBg,
      colorScheme: const ColorScheme.dark(
        primary: kCyan,
        secondary: kBlue,
        tertiary: kGreen,
        surface: kCard,
        onSurface: Colors.white,
      ),
      appBarTheme: const AppBarTheme(
        backgroundColor: Color(0xE6041527),
        foregroundColor: Colors.white,
        elevation: 0,
      ),
      cardTheme: CardThemeData(
        color: kCard,
        elevation: 6,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(20),
          side: BorderSide(color: kCyan.withOpacity(.45)),
        ),
      ),
      filledButtonTheme: FilledButtonThemeData(
        style: FilledButton.styleFrom(
          backgroundColor: kCyan,
          foregroundColor: const Color(0xFF00131C),
          textStyle: const TextStyle(fontWeight: FontWeight.w800, letterSpacing: .6),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
        ),
      ),
      dialogTheme: DialogThemeData(
        backgroundColor: kBg2,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(20),
          side: BorderSide(color: kCyan.withOpacity(.5)),
        ),
      ),
      snackBarTheme: SnackBarThemeData(
        backgroundColor: kCard2,
        contentTextStyle: const TextStyle(color: Colors.white),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(14),
          side: BorderSide(color: kCyan.withOpacity(.5)),
        ),
        behavior: SnackBarBehavior.floating,
      ),
      focusColor: kCyan.withOpacity(.30),
      // Menús (v2.0.6, pedido de Mauricio: que se vean muy bien):
      // hojas inferiores y menús emergentes en cristal eléctrico 3D,
      // con borde cian, contraste alto y foco visible en TV.
      bottomSheetTheme: BottomSheetThemeData(
        backgroundColor: Colors.transparent,
        modalBackgroundColor: Colors.transparent,
        surfaceTintColor: Colors.transparent,
        elevation: 24,
        shape: RoundedRectangleBorder(
          borderRadius: const BorderRadius.vertical(top: Radius.circular(28)),
          side: BorderSide(color: kCyan.withOpacity(.55), width: 1.4),
        ),
      ),
      popupMenuTheme: PopupMenuThemeData(
        color: kCard2,
        surfaceTintColor: Colors.transparent,
        elevation: 18,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(18),
          side: BorderSide(color: kCyan.withOpacity(.55), width: 1.2),
        ),
        textStyle: const TextStyle(
            color: Colors.white, fontSize: 16, fontWeight: FontWeight.w600),
      ),
      listTileTheme: ListTileThemeData(
        iconColor: kCyan,
        textColor: Colors.white,
        minTileHeight: 60,
        contentPadding: const EdgeInsets.symmetric(horizontal: 18, vertical: 4),
        titleTextStyle: const TextStyle(
            color: Colors.white, fontSize: 16.5, fontWeight: FontWeight.w600),
        subtitleTextStyle:
            TextStyle(color: Colors.white.withOpacity(.68), fontSize: 13.5),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        selectedTileColor: kCyan.withOpacity(.18),
      ),
      dividerColor: kCyan.withOpacity(.18),
    );

/// Decoración cristal 3D reutilizable. [accent] tiñe borde y resplandor;
/// con foco el borde se vuelve cian brillante y grueso (visible en TV).
BoxDecoration card3d({bool focused = false, double radius = 20, Color accent = kCyan}) =>
    BoxDecoration(
      gradient: LinearGradient(
        colors: [
          Color.alphaBlend(accent.withOpacity(focused ? .20 : .10), kCard2),
          kCard,
          const Color(0xFF041527),
        ],
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
      ),
      borderRadius: BorderRadius.circular(radius),
      border: Border.all(
        color: focused ? kCyan : accent.withOpacity(.45),
        width: focused ? 2.6 : 1.1,
      ),
      boxShadow: [
        BoxShadow(color: Colors.black.withOpacity(.60), blurRadius: 14, offset: const Offset(0, 6)),
        BoxShadow(
          color: (focused ? kCyan : accent).withOpacity(focused ? .55 : .16),
          blurRadius: focused ? 22 : 10,
          spreadRadius: focused ? 1 : 0,
        ),
      ],
    );

// ─────────────────────────────────────────────────────────────────────────────
// Fondo eléctrico: degradado azul noche + partículas a la deriva + venas de
// rayo muy sutiles. Envuelve cualquier pantalla: ElectricBackground(child: …)
// ─────────────────────────────────────────────────────────────────────────────
class ElectricBackground extends StatefulWidget {
  final Widget child;
  const ElectricBackground({super.key, required this.child});
  @override
  State<ElectricBackground> createState() => _ElectricBackgroundState();
}

class _ElectricBackgroundState extends State<ElectricBackground>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c =
      AnimationController(vsync: this, duration: const Duration(seconds: 24))..repeat();

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => DecoratedBox(
        decoration: const BoxDecoration(
          gradient: RadialGradient(
            center: Alignment(0, -0.9),
            radius: 1.6,
            colors: [Color(0xFF0A2A52), Color(0xFF041527), kBg],
            stops: [0, .45, 1],
          ),
        ),
        child: Stack(
          fit: StackFit.expand,
          children: [
            RepaintBoundary(
              child: AnimatedBuilder(
                animation: _c,
                builder: (_, __) => CustomPaint(painter: _BackdropPainter((_c.value * 480).round() / 480)), // ~20 fps: fondo suave sin gastar GPU
              ),
            ),
            widget.child,
          ],
        ),
      );
}

class _BackdropPainter extends CustomPainter {
  final double t; // 0..1 bucle lento
  _BackdropPainter(this.t);

  @override
  void paint(Canvas canvas, Size size) {
    final rnd = math.Random(87); // semilla fija: patrón estable entre frames
    // Venas de rayo tenues en los bordes.
    for (var v = 0; v < 5; v++) {
      final fromLeft = v.isEven;
      var p = Offset(fromLeft ? -10 : size.width + 10,
          size.height * (0.08 + 0.22 * v) + rnd.nextDouble() * 40);
      final path = Path()..moveTo(p.dx, p.dy);
      final steps = 7 + rnd.nextInt(5);
      for (var i = 0; i < steps; i++) {
        p = Offset(
          p.dx + (fromLeft ? 1 : -1) * (size.width * .055) * (0.6 + rnd.nextDouble()),
          p.dy + (rnd.nextDouble() - .5) * 90,
        );
        path.lineTo(p.dx, p.dy);
      }
      final pulse = .05 + .035 * math.sin((t * 2 * math.pi) + v * 1.7);
      canvas.drawPath(
        path,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 5
          ..strokeJoin = StrokeJoin.round
          ..color = kBlue.withOpacity(pulse)
          ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 6),
      );
      canvas.drawPath(
        path,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.1
          ..strokeJoin = StrokeJoin.round
          ..color = kCyan.withOpacity(pulse * 1.8),
      );
    }
    // Partículas / chispas a la deriva ascendente.
    for (var i = 0; i < 40; i++) {
      final seedX = rnd.nextDouble(), seedY = rnd.nextDouble();
      final speed = .008 + rnd.nextDouble() * .02;
      final y = (seedY - t * speed * 10) % 1.0;
      final x = (seedX + .012 * math.sin(t * 2 * math.pi + i)) % 1.0;
      final twinkle = .25 + .75 * (0.5 + 0.5 * math.sin(t * 4 * math.pi + i * 2.3));
      final r = .8 + rnd.nextDouble() * 1.9;
      canvas.drawCircle(
        Offset(x * size.width, y * size.height),
        r,
        Paint()
          ..color = (i % 5 == 0 ? Colors.white : kCyan).withOpacity(.35 * twinkle),
      );
    }
  }

  @override
  bool shouldRepaint(_BackdropPainter old) => old.t != t;
}

// ─────────────────────────────────────────────────────────────────────────────
// Efecto eléctrico real: rayos quebrados con ramas y chispas que nacen del
// punto tocado (o del centro al ganar foco D-pad) y se desvanecen con glow.
// ─────────────────────────────────────────────────────────────────────────────
class _Bolt {
  final List<Offset> points; // relativos al origen, en px
  final double width;
  const _Bolt(this.points, this.width);
}

List<_Bolt> _makeBolts(math.Random rnd, double reach) {
  final bolts = <_Bolt>[];
  final mains = 5 + rnd.nextInt(4); // 5-8 rayos principales
  for (var b = 0; b < mains; b++) {
    final angle = rnd.nextDouble() * math.pi * 2;
    final len = reach * (0.55 + rnd.nextDouble() * 0.75);
    final steps = 5 + rnd.nextInt(5);
    final pts = <Offset>[Offset.zero];
    var p = Offset.zero;
    for (var i = 1; i <= steps; i++) {
      final seg = len / steps;
      final jitter = (rnd.nextDouble() - .5) * seg * 1.15;
      p += Offset(math.cos(angle) * seg - math.sin(angle) * jitter,
          math.sin(angle) * seg + math.cos(angle) * jitter);
      pts.add(p);
      // Rama secundaria ocasional, más corta y fina.
      if (i > 1 && i < steps && rnd.nextDouble() < .38) {
        final branch = <Offset>[p];
        var bp = p;
        final bAngle = angle + (rnd.nextDouble() - .5) * 1.6;
        for (var j = 0; j < 3; j++) {
          final bs = seg * .55;
          bp += Offset(math.cos(bAngle) * bs + (rnd.nextDouble() - .5) * bs,
              math.sin(bAngle) * bs + (rnd.nextDouble() - .5) * bs);
          branch.add(bp);
        }
        bolts.add(_Bolt(branch, 1.1));
      }
    }
    bolts.add(_Bolt(pts, 1.8 + rnd.nextDouble() * 1.2));
  }
  return bolts;
}

class _LightningPainter extends CustomPainter {
  final double progress; // 0..1
  final Offset origin;
  final List<_Bolt> bolts;
  final List<Offset> sparks;
  final Color color;
  const _LightningPainter(this.progress, this.origin, this.bolts, this.sparks, this.color);

  @override
  void paint(Canvas canvas, Size size) {
    if (progress <= 0 || progress >= 1) return;
    // Crece rápido (primer 35%) y se apaga con parpadeo eléctrico.
    final grow = Curves.easeOut.transform((progress / .35).clamp(0.0, 1.0));
    final flicker = progress < .35
        ? 1.0
        : (0.55 + 0.45 * math.sin(progress * 46)) * (1 - (progress - .35) / .65);
    final alpha = flicker.clamp(0.0, 1.0);
    for (final bolt in bolts) {
      final visible = math.max(2, (bolt.points.length * grow).ceil());
      final path = Path()..moveTo(origin.dx + bolt.points.first.dx, origin.dy + bolt.points.first.dy);
      for (var i = 1; i < visible && i < bolt.points.length; i++) {
        path.lineTo(origin.dx + bolt.points[i].dx, origin.dy + bolt.points[i].dy);
      }
      // Halo cian difuso → cuerpo azul → núcleo blanco.
      canvas.drawPath(
          path,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = bolt.width * 4.2
            ..strokeCap = StrokeCap.round
            ..strokeJoin = StrokeJoin.round
            ..color = color.withOpacity(.38 * alpha)
            ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 5));
      canvas.drawPath(
          path,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = bolt.width * 1.9
            ..strokeCap = StrokeCap.round
            ..strokeJoin = StrokeJoin.round
            ..color = color.withOpacity(.85 * alpha));
      canvas.drawPath(
          path,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = bolt.width * .8
            ..strokeCap = StrokeCap.round
            ..strokeJoin = StrokeJoin.round
            ..color = Colors.white.withOpacity(.95 * alpha));
    }
    // Chispas que salen despedidas.
    for (final s in sparks) {
      final pos = origin + s * Curves.easeOut.transform(progress);
      canvas.drawCircle(
          pos,
          1.6 * (1 - progress) + .4,
          Paint()
            ..color = Colors.white.withOpacity(.9 * alpha)
            ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 2));
    }
    // Destello en el origen.
    canvas.drawCircle(
        origin,
        16 * grow * (1 - progress * .6),
        Paint()
          ..color = color.withOpacity(.35 * alpha)
          ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 10));
  }

  @override
  bool shouldRepaint(_LightningPainter old) =>
      old.progress != progress || old.bolts != bolts || old.origin != origin;
}

/// Envuelve cualquier widget con el efecto eléctrico: dispara rayos/chispas
/// al tocar (desde el punto tocado) y al recibir foco con el D-pad (desde el
/// centro). Enter/Espacio/botón A del mando activan [onTap] con descarga.
/// Usa [builder] si el contenido necesita saber si tiene foco (borde, escala).
class ElectricTap extends StatefulWidget {
  final Widget? child;
  final Widget Function(BuildContext context, bool focused)? builder;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;
  /// Tecla MENU del mando: si existe, abre el menú en vez de seleccionar.
  final VoidCallback? onMenu;
  final double borderRadius;
  final Color sparkColor;
  final bool autofocus;
  final FocusNode? focusNode;
  final bool scaleOnFocus;

  const ElectricTap({
    super.key,
    this.child,
    this.builder,
    this.onTap,
    this.onLongPress,
    this.onMenu,
    this.borderRadius = 20,
    this.sparkColor = kCyan,
    this.autofocus = false,
    this.focusNode,
    this.scaleOnFocus = true,
  }) : assert(child != null || builder != null);

  @override
  State<ElectricTap> createState() => _ElectricTapState();
}

class _ElectricTapState extends State<ElectricTap> with SingleTickerProviderStateMixin {
  late final AnimationController _fx =
      AnimationController(vsync: this, duration: const Duration(milliseconds: 620));
  final _rnd = math.Random();
  bool _focused = false;
  bool _pressed = false;
  Offset _origin = Offset.zero;
  List<_Bolt> _bolts = const [];
  List<Offset> _sparks = const [];
  Size _size = Size.zero;

  @override
  void dispose() {
    _fx.dispose();
    super.dispose();
  }

  void _discharge(Offset origin) {
    final reach = math.max(_size.width, _size.height) * .62 + 26;
    setState(() {
      _origin = origin;
      _bolts = _makeBolts(_rnd, reach);
      _sparks = List.generate(14, (_) {
        final a = _rnd.nextDouble() * math.pi * 2;
        final d = reach * (0.35 + _rnd.nextDouble() * 0.8);
        return Offset(math.cos(a) * d, math.sin(a) * d);
      });
    });
    _fx.forward(from: 0);
  }

  DateTime? _okDownAt;
  bool _longFired = false;
  bool _isOk(LogicalKeyboardKey k) =>
      k == LogicalKeyboardKey.enter ||
      k == LogicalKeyboardKey.numpadEnter ||
      k == LogicalKeyboardKey.select ||
      k == LogicalKeyboardKey.space ||
      k == LogicalKeyboardKey.gameButtonA;
  // D-pad: OK corto = tocar; OK mantenido (>=600 ms) o tecla de menú
  // contextual = pulsación larga (antes en TV no había forma de
  // seleccionar con el mando: el OK siempre disparaba onTap al bajar).
  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (event.logicalKey == LogicalKeyboardKey.contextMenu &&
        event is KeyDownEvent) {
      final action = widget.onMenu ?? widget.onLongPress;
      if (action != null) {
        _discharge(Offset(_size.width / 2, _size.height / 2));
        action.call();
        return KeyEventResult.handled;
      }
    }
    if (!_isOk(event.logicalKey)) return KeyEventResult.ignored;
    if (event is KeyDownEvent) {
      _okDownAt = DateTime.now();
      _longFired = false;
      if (widget.onLongPress == null) {
        _discharge(Offset(_size.width / 2, _size.height / 2));
        widget.onTap?.call();
      }
      return KeyEventResult.handled;
    }
    if (event is KeyRepeatEvent) {
      if (!_longFired &&
          widget.onLongPress != null &&
          _okDownAt != null &&
          DateTime.now().difference(_okDownAt!).inMilliseconds >= 600) {
        _longFired = true;
        _discharge(Offset(_size.width / 2, _size.height / 2));
        widget.onLongPress!.call();
      }
      return KeyEventResult.handled;
    }
    if (event is KeyUpEvent) {
      if (widget.onLongPress != null && !_longFired) {
        final held = _okDownAt == null
            ? 0
            : DateTime.now().difference(_okDownAt!).inMilliseconds;
        _discharge(Offset(_size.width / 2, _size.height / 2));
        if (held >= 600) {
          widget.onLongPress!.call();
        } else {
          widget.onTap?.call();
        }
      }
      _okDownAt = null;
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    final content = widget.builder?.call(context, _focused) ?? widget.child!;
    return Focus(
      focusNode: widget.focusNode,
      autofocus: widget.autofocus,
      canRequestFocus: widget.onTap != null || widget.onLongPress != null,
      onFocusChange: (v) {
        setState(() => _focused = v);
        if (v) {
          // Descarga al aterrizar el foco D-pad (tras medir el tamaño).
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted && _focused) _discharge(Offset(_size.width / 2, _size.height / 2));
          });
        }
      },
      onKeyEvent: _onKey,
      child: Semantics(
        button: widget.onTap != null,
        // InkWell (v2.0.1): toque fiable en móvil; canRequestFocus:false
        // para que el D-pad lo gestione solo el Focus exterior (sin doble
        // activación). La descarga eléctrica se mantiene en onTapDown.
        child: Material(
          color: Colors.transparent,
          child: InkWell(
          canRequestFocus: false,
          borderRadius: BorderRadius.circular(widget.borderRadius),
          splashColor: widget.sparkColor.withOpacity(.18),
          highlightColor: widget.sparkColor.withOpacity(.10),
          onTapDown: (d) {
            setState(() => _pressed = true);
            _discharge(d.localPosition);
          },
          onTapCancel: () => setState(() => _pressed = false),
          onTap: widget.onTap == null
              ? null
              : () {
                  setState(() => _pressed = false);
                  widget.onTap!.call();
                },
          onLongPress: widget.onLongPress == null
              ? null
              : () {
                  _discharge(Offset(_size.width / 2, _size.height / 2));
                  widget.onLongPress!.call();
                },
          child: LayoutBuilder(builder: (context, constraints) {
            // Tamaño para centrar la descarga de foco/mando.
            WidgetsBinding.instance.addPostFrameCallback((_) {
              final box = context.findRenderObject() as RenderBox?;
              if (box != null && box.hasSize) _size = box.size;
            });
            return AnimatedScale(
              scale: _pressed ? .965 : (_focused && widget.scaleOnFocus ? 1.035 : 1),
              duration: const Duration(milliseconds: 140),
              curve: Curves.easeOut,
              child: Stack(
                clipBehavior: Clip.none,
                children: [
                  content,
                  Positioned.fill(
                    child: IgnorePointer(
                      child: AnimatedBuilder(
                        animation: _fx,
                        builder: (_, __) => CustomPaint(
                          painter: _LightningPainter(
                              _fx.value, _origin, _bolts, _sparks, widget.sparkColor),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            );
          }),
          ),
        ),
      ),
    );
  }
}

/// Tarjeta cristal grande con efecto eléctrico al tocar / foco D-pad.
/// Es la pieza principal de la home y sirve para cualquier lista.
class ElectricCard extends StatelessWidget {
  final Widget child;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;
  final VoidCallback? onMenu;
  final EdgeInsetsGeometry padding;
  final double radius;
  final Color accent;
  final bool autofocus;

  const ElectricCard({
    super.key,
    required this.child,
    this.onTap,
    this.onLongPress,
    this.onMenu,
    this.padding = const EdgeInsets.all(16),
    this.radius = 20,
    this.accent = kCyan,
    this.autofocus = false,
  });

  @override
  Widget build(BuildContext context) => ElectricTap(
        onTap: onTap,
        onLongPress: onLongPress,
        onMenu: onMenu,
        borderRadius: radius,
        sparkColor: accent,
        autofocus: autofocus,
        builder: (_, focused) => Container(
          decoration: card3d(focused: focused, radius: radius, accent: accent),
          padding: padding,
          child: child,
        ),
      );
}

/// Compatibilidad con explorer.dart / viewers.dart: misma API de antes,
/// ahora con cristal eléctrico y descarga al tocar/foco.
class FocusCard extends StatelessWidget {
  final Widget child;
  final VoidCallback? onTap;
  final VoidCallback? onLong;
  final VoidCallback? onMenu;
  final bool autofocus;
  const FocusCard(
      {super.key,
      required this.child,
      this.onTap,
      this.onLong,
      this.onMenu,
      this.autofocus = false});

  @override
  Widget build(BuildContext context) => ElectricCard(
        onTap: onTap,
        onLongPress: onLong,
        onMenu: onMenu,
        autofocus: autofocus,
        padding: const EdgeInsets.all(12),
        radius: 18,
        child: child,
      );
}

// ─────────────────────────────────────────────────────────────────────────────
// Icono esfera 3D: degradado radial, brillo especular, sombra y glow de color.
// ─────────────────────────────────────────────────────────────────────────────
class OrbIcon3D extends StatelessWidget {
  final IconData icon;
  final Color color;
  final double size;
  const OrbIcon3D({super.key, required this.icon, required this.color, this.size = 56});

  @override
  Widget build(BuildContext context) {
    final light = Color.lerp(color, Colors.white, .45)!;
    final dark = Color.lerp(color, const Color(0xFF020B18), .45)!;
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        gradient: RadialGradient(
          center: const Alignment(-.45, -.55),
          radius: 1.25,
          colors: [light, color, dark],
          stops: const [0, .55, 1],
        ),
        border: Border.all(color: Colors.white.withOpacity(.35), width: 1),
        boxShadow: [
          BoxShadow(color: color.withOpacity(.55), blurRadius: size * .32, offset: Offset(0, size * .10)),
          BoxShadow(color: Colors.black.withOpacity(.55), blurRadius: size * .18, offset: Offset(0, size * .14)),
        ],
      ),
      child: Stack(
        children: [
          // Brillo especular superior.
          Positioned(
            left: size * .16,
            top: size * .08,
            child: Container(
              width: size * .42,
              height: size * .26,
              decoration: BoxDecoration(
                borderRadius: BorderRadius.all(Radius.elliptical(size * .21, size * .13)),
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [Colors.white.withOpacity(.85), Colors.white.withOpacity(0)],
                ),
              ),
            ),
          ),
          Center(
            child: Icon(
              icon,
              size: size * .52,
              color: Colors.white,
              shadows: const [Shadow(color: Colors.black54, blurRadius: 4, offset: Offset(0, 2))],
            ),
          ),
        ],
      ),
    );
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// Iconos 3D por tipo de archivo (para explorer.dart y cualquier lista).
//
// Uso:
//   FileIcon3D(name: item.name, isDir: item.isDir, size: 52)
//   FileIcon3D(ext: 'pdf')
//   fileKindFor('mp4') · fileColorFor('mp4') · fileIconFor('mp4')
// ─────────────────────────────────────────────────────────────────────────────
enum FileKind { folder, image, video, audio, pdf, apk, archive, document, code, other }

const _codeExts = {
  'dart', 'kt', 'kts', 'java', 'py', 'js', 'ts', 'html', 'css', 'c', 'cpp', 'h',
  'cs', 'go', 'rs', 'php', 'rb', 'swift', 'sh', 'json', 'xml', 'yml', 'yaml',
};
// Conjuntos únicos: la fuente de verdad es models.dart (antes theme
// tenía los suyos y divergían: .m4v/.svg lucían icono pero no se abrían).
const _imageExts = models.imageExts;
const _videoExts = models.videoExts;
const _audioExts = models.audioExts;
const _archiveExts = models.archiveExts;
const _docExts = models.docExts;

FileKind fileKindFor(String ext, {bool isDir = false}) {
  if (isDir) return FileKind.folder;
  final e = ext.toLowerCase().replaceFirst('.', '');
  if (_imageExts.contains(e)) return FileKind.image;
  if (_videoExts.contains(e)) return FileKind.video;
  if (_audioExts.contains(e)) return FileKind.audio;
  if (e == 'pdf') return FileKind.pdf;
  if (e == 'apk' || e == 'aab' || e == 'xapk') return FileKind.apk;
  if (_archiveExts.contains(e)) return FileKind.archive;
  if (_codeExts.contains(e)) return FileKind.code;
  if (_docExts.contains(e)) return FileKind.document;
  return FileKind.other;
}

Color fileColorForKind(FileKind kind) => switch (kind) {
      FileKind.folder => kFolder, // lima suave, único de carpetas
      FileKind.image => kViolet, // violeta
      FileKind.video => kPink, // rojo/rosa
      FileKind.audio => kGreen, // verde
      FileKind.pdf => kRed, // rojo
      FileKind.apk => const Color(0xFF3DDC84), // verde Android
      FileKind.archive => kOrange, // naranja
      FileKind.document => kBlue, // azul
      FileKind.code => kCyan, // cian
      FileKind.other => const Color(0xFF4FC3F7),
    };

IconData fileIconForKind(FileKind kind) => switch (kind) {
      FileKind.folder => Icons.folder,
      FileKind.image => Icons.image,
      FileKind.video => Icons.play_circle_fill,
      FileKind.audio => Icons.music_note,
      FileKind.pdf => Icons.picture_as_pdf,
      FileKind.apk => Icons.android,
      FileKind.archive => Icons.inventory_2,
      FileKind.document => Icons.description,
      FileKind.code => Icons.code,
      FileKind.other => Icons.insert_drive_file,
    };

Color fileColorFor(String ext, {bool isDir = false}) =>
    fileColorForKind(fileKindFor(ext, isDir: isDir));
IconData fileIconFor(String ext, {bool isDir = false}) =>
    fileIconForKind(fileKindFor(ext, isDir: isDir));

/// Esfera 3D con glifo y color según el tipo de archivo.
/// Pasa [name] (se extrae la extensión) o directamente [ext].
class FileIcon3D extends StatelessWidget {
  final String? name;
  final String? ext;
  final bool isDir;
  final double size;
  const FileIcon3D({super.key, this.name, this.ext, this.isDir = false, this.size = 52});

  @override
  Widget build(BuildContext context) {
    final e = ext ??
        ((name != null && name!.contains('.')) ? name!.split('.').last : '');
    final kind = fileKindFor(e, isDir: isDir);
    return OrbIcon3D(icon: fileIconForKind(kind), color: fileColorForKind(kind), size: size);
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// Anillo de almacenamiento con % en el centro (arco degradado cian→azul con
// glow, animado al cambiar el valor).
// ─────────────────────────────────────────────────────────────────────────────
class StorageRing extends StatelessWidget {
  final double fraction; // 0..1 usado
  final double size;
  const StorageRing({super.key, required this.fraction, this.size = 132});

  @override
  Widget build(BuildContext context) => TweenAnimationBuilder<double>(
        tween: Tween(end: fraction.clamp(0.0, 1.0)),
        duration: const Duration(milliseconds: 900),
        curve: Curves.easeOutCubic,
        builder: (_, v, __) => SizedBox(
          width: size,
          height: size,
          child: Stack(
            alignment: Alignment.center,
            children: [
              CustomPaint(size: Size.square(size), painter: _RingPainter(v)),
              Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    '${(v * 100).round()}%',
                    style: TextStyle(
                      fontSize: size * .27,
                      fontWeight: FontWeight.w900,
                      color: Colors.white,
                      shadows: const [Shadow(color: kCyan, blurRadius: 14)],
                    ),
                  ),
                  Text(
                    'usado',
                    style: TextStyle(fontSize: size * .105, color: Colors.white70, letterSpacing: 1.2),
                  ),
                ],
              ),
            ],
          ),
        ),
      );
}

class _RingPainter extends CustomPainter {
  final double fraction;
  const _RingPainter(this.fraction);

  @override
  void paint(Canvas canvas, Size size) {
    final stroke = size.width * .085;
    final rect = Offset(stroke / 2, stroke / 2) & Size(size.width - stroke, size.height - stroke);
    // Pista.
    canvas.drawArc(
      rect,
      0,
      math.pi * 2,
      false,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = stroke
        ..color = Colors.white.withOpacity(.10),
    );
    if (fraction <= 0) return;
    final sweep = math.pi * 2 * fraction;
    final shader = SweepGradient(
      startAngle: -math.pi / 2,
      endAngle: -math.pi / 2 + math.pi * 2,
      colors: const [kCyan, kBlue, kViolet, kCyan],
    ).createShader(rect);
    // Glow + arco principal.
    canvas.drawArc(
      rect,
      -math.pi / 2,
      sweep,
      false,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = stroke * 1.5
        ..strokeCap = StrokeCap.round
        ..color = kCyan.withOpacity(.35)
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 8),
    );
    canvas.drawArc(
      rect,
      -math.pi / 2,
      sweep,
      false,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = stroke
        ..strokeCap = StrokeCap.round
        ..shader = shader,
    );
  }

  @override
  bool shouldRepaint(_RingPainter old) => old.fraction != fraction;
}

/// Título de sección con línea eléctrica.
class SectionTitle extends StatelessWidget {
  final String text;
  const SectionTitle(this.text, {super.key});

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(top: 22, bottom: 12),
        child: Row(
          children: [
            const Icon(Icons.bolt, color: kCyan, size: 18),
            const SizedBox(width: 6),
            Text(
              text.toUpperCase(),
              style: const TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w800,
                letterSpacing: 2.2,
                color: Colors.white,
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Container(
                height: 1.4,
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    colors: [kCyan.withOpacity(.7), kBlue.withOpacity(0)],
                  ),
                ),
              ),
            ),
          ],
        ),
      );
}


// ─────────────────────────────────────────────────────────────────────────────
// Menús eléctricos 3D (v2.0.6): hoja inferior de cristal con asa, título,
// separadores luminosos y opciones como tarjetas con icono esfera, descarga
// eléctrica al tocar y foco D-pad muy visible en TV.
// Uso: showModalBottomSheet(backgroundColor: Colors.transparent,
//   isScrollControlled: true,
//   builder: (_) => ElectricMenuSheet(title: '…', children: [
//     ElectricMenuItem(icon: Icons.open_in_new, label: 'Abrir', onTap: …),
//   ]))
// ─────────────────────────────────────────────────────────────────────────────
class ElectricMenuSheet extends StatelessWidget {
  final String? title;
  final String? subtitle;
  final List<Widget> children;
  const ElectricMenuSheet({super.key, this.title, this.subtitle, required this.children});

  @override
  Widget build(BuildContext context) {
    final maxH = MediaQuery.sizeOf(context).height * .82;
    return Container(
      constraints: BoxConstraints(maxHeight: maxH),
      decoration: BoxDecoration(
        gradient: const LinearGradient(
          colors: [Color(0xFF0B2E55), Color(0xFF07203C), Color(0xFF030F22)],
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
        ),
        borderRadius: const BorderRadius.vertical(top: Radius.circular(28)),
        border: Border(
          top: BorderSide(color: kCyan.withOpacity(.75), width: 1.6),
          left: BorderSide(color: kCyan.withOpacity(.35)),
          right: BorderSide(color: kCyan.withOpacity(.35)),
        ),
        boxShadow: [
          BoxShadow(color: kCyan.withOpacity(.35), blurRadius: 28, offset: const Offset(0, -6)),
          const BoxShadow(color: Colors.black87, blurRadius: 24, offset: Offset(0, -4)),
        ],
      ),
      child: SafeArea(
        top: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const SizedBox(height: 10),
            Container(
              width: 52,
              height: 5,
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(3),
                gradient: const LinearGradient(colors: [kCyan, kBlue]),
                boxShadow: [BoxShadow(color: kCyan.withOpacity(.7), blurRadius: 8)],
              ),
            ),
            if (title != null) ...[
              const SizedBox(height: 14),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 22),
                child: Column(
                  children: [
                    Text(title!,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        textAlign: TextAlign.center,
                        style: const TextStyle(
                            fontSize: 17,
                            fontWeight: FontWeight.w800,
                            color: Colors.white,
                            shadows: [Shadow(color: kCyan, blurRadius: 10)])),
                    if (subtitle != null) ...[
                      const SizedBox(height: 3),
                      Text(subtitle!,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          textAlign: TextAlign.center,
                          style: TextStyle(
                              fontSize: 12.5, color: Colors.white.withOpacity(.62))),
                    ],
                  ],
                ),
              ),
              const SizedBox(height: 12),
              Container(
                height: 1.4,
                margin: const EdgeInsets.symmetric(horizontal: 22),
                decoration: BoxDecoration(
                  gradient: LinearGradient(colors: [
                    kCyan.withOpacity(0),
                    kCyan.withOpacity(.8),
                    kBlue.withOpacity(.8),
                    kCyan.withOpacity(0),
                  ]),
                ),
              ),
            ],
            // Sin Flexible/ListView shrinkWrap: en una Column de tamaño
            // mínimo eso dejaba la hoja vacía en el teléfono de Mauricio.
            // Altura determinista y scroll solo si hace falta.
            ConstrainedBox(
              constraints: BoxConstraints(maxHeight: maxH - 110),
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(14, 12, 14, 16),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (var i = 0; i < children.length; i++) ...[
                      if (i > 0) const SizedBox(height: 8),
                      children[i],
                    ],
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class ElectricMenuItem extends StatelessWidget {
  final IconData icon;
  final String label;
  final String? subtitle;
  final Color color;
  final bool autofocus;
  final VoidCallback onTap;
  const ElectricMenuItem({
    super.key,
    required this.icon,
    required this.label,
    this.subtitle,
    this.color = kCyan,
    this.autofocus = false,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) => ElectricTap(
        borderRadius: 16,
        sparkColor: color,
        autofocus: autofocus,
        onTap: onTap,
        builder: (_, focused) => Container(
          decoration: card3d(focused: focused, radius: 16, accent: color),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          child: Row(
            children: [
              OrbIcon3D(icon: icon, color: color, size: 44),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(label,
                        style: const TextStyle(
                            fontSize: 16.5,
                            fontWeight: FontWeight.w700,
                            color: Colors.white)),
                    if (subtitle != null)
                      Text(subtitle!,
                          style: TextStyle(
                              fontSize: 13, color: Colors.white.withOpacity(.68))),
                  ],
                ),
              ),
              Icon(Icons.chevron_right,
                  color: focused ? kCyan : Colors.white38, size: 22),
            ],
          ),
        ),
      );
}

// ─────────────────────────────────────────────────────────────────────────────
// Menú de elemento como DIÁLOGO (v2.0.18). La hoja inferior eléctrica
// (ElectricMenuSheet) volvió a salir vacía en el teléfono de Mauricio al
// pulsar el ⋮ de un elemento (v2.0.17), igual que pasó en v2.0.10–v2.0.12
// con Compartir: en su teléfono la hoja se pinta sin contenido. Los
// diálogos (Compartir v2.0.12, Eliminar, Renombrar) sí funcionan siempre,
// así que el menú ⋮ pasa a diálogo: altura explícita, lista desplazable
// de opciones planas y, si la construcción de opciones fallara, el error
// se muestra dentro del propio menú en vez de una hoja vacía.
// ─────────────────────────────────────────────────────────────────────────────
class MenuOption {
  final IconData icon;
  final String label;
  final Color color;
  final bool destructive;
  final FutureOr<void> Function() action;
  const MenuOption(this.icon, this.label, this.action,
      {this.color = kCyan, this.destructive = false});
}

/// Muestra el menú de un elemento como diálogo y devuelve la opción
/// elegida (o null si se cancela). Nunca devuelve una pantalla vacía:
/// sin opciones muestra [error] o un aviso visible.
Future<MenuOption?> showItemMenuDialog(
  BuildContext context, {
  required String title,
  String? subtitle,
  required List<MenuOption> options,
  String? error,
}) {
  return showDialog<MenuOption>(
    context: context,
    builder: (c) {
      final h = MediaQuery.sizeOf(c).height;
      final firstFocus = options.indexWhere((o) => !o.destructive);
      return Dialog(
        backgroundColor: const Color(0xFF07203C),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(24),
          side: BorderSide(color: kCyan.withOpacity(.55), width: 1.4),
        ),
        insetPadding: const EdgeInsets.symmetric(horizontal: 18, vertical: 24),
        child: ConstrainedBox(
          constraints: BoxConstraints(maxWidth: 560, maxHeight: h * .78),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 16, 20, 4),
                child: Text(title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                        fontSize: 17,
                        fontWeight: FontWeight.w800,
                        color: Colors.white)),
              ),
              if (subtitle != null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 0, 20, 4),
                  child: Text(subtitle,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                          fontSize: 12.5,
                          color: Colors.white.withOpacity(.62))),
                ),
              const Divider(height: 16),
              if (options.isEmpty)
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 8, 20, 16),
                  child: Text(
                    error != null
                        ? 'No se pudo construir el menú: $error'
                        : 'Este elemento no tiene opciones disponibles.',
                    style: const TextStyle(color: kRed, fontSize: 14),
                  ),
                )
              else
                Flexible(
                  child: ListView.separated(
                    shrinkWrap: true,
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    itemCount: options.length,
                    separatorBuilder: (_, __) => const SizedBox(height: 2),
                    itemBuilder: (_, i) {
                      final o = options[i];
                      return ListTile(
                        autofocus: i == firstFocus,
                        shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(14)),
                        leading: Icon(o.icon,
                            color: o.destructive ? kRed : o.color, size: 26),
                        title: Text(o.label,
                            style: TextStyle(
                                fontSize: 16,
                                fontWeight: FontWeight.w700,
                                color: o.destructive ? kRed : Colors.white)),
                        trailing: const Icon(Icons.chevron_right,
                            color: Colors.white38, size: 22),
                        onTap: () => Navigator.pop(c, o),
                      );
                    },
                  ),
                ),
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 6, 12, 12),
                child: TextButton(
                  onPressed: () => Navigator.pop(c),
                  child: const Text('Cancelar'),
                ),
              ),
            ],
          ),
        ),
      );
    },
  );
}

// ─────────────────────────────────────────────────────────────────────────────
// Barra de acciones de selección múltiple (explorador/biblioteca/búsqueda):
// botones CON ETIQUETA, bien visibles, desplazables en horizontal y
// enfocables con D-pad en TV (foco dorado). Pedida por Mauricio al ver que
// con 49 seleccionados no aparecía ningún botón de acción.
// ─────────────────────────────────────────────────────────────────────────────
class SelAction {
  final IconData icon; final String label; final Color color;
  final VoidCallback? onPressed;
  const SelAction(this.icon, this.label, this.onPressed, {this.color = kCyan});
}

class SelectionActionBar extends StatelessWidget {
  final int count; final List<SelAction> actions; final VoidCallback onClear;
  const SelectionActionBar({super.key, required this.count,
      required this.actions, required this.onClear});
  @override
  Widget build(BuildContext context) => Container(
        margin: const EdgeInsets.fromLTRB(10, 6, 10, 6),
        padding: const EdgeInsets.fromLTRB(12, 8, 6, 8),
        decoration: BoxDecoration(
          gradient: const LinearGradient(colors: [kCard2, kCard]),
          borderRadius: BorderRadius.circular(18),
          border: Border.all(color: kCyan.withOpacity(.65), width: 1.4),
          boxShadow: [BoxShadow(color: kCyan.withOpacity(.30),
              blurRadius: 16, offset: const Offset(0, 4))],
        ),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            const Icon(Icons.check_circle, color: kGreen, size: 20),
            const SizedBox(width: 8),
            Expanded(child: Text('$count seleccionado(s)',
                style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 15))),
            IconButton(icon: const Icon(Icons.close), tooltip: 'Limpiar selección',
                onPressed: onClear),
          ]),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(children: [
              for (final a in actions) Padding(
                padding: const EdgeInsets.only(right: 8),
                child: FilledButton.icon(
                  autofocus: a == actions.firstWhere((x) => !x.label.startsWith('Eliminar'), orElse: () => actions.first),
                  onPressed: a.onPressed,
                  icon: Icon(a.icon, size: 19),
                  label: Text(a.label,
                      style: const TextStyle(fontWeight: FontWeight.w700)),
                  style: FilledButton.styleFrom(
                    backgroundColor: a.color,
                    foregroundColor: const Color(0xFF02131F),
                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                    shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(14)),
                  ).copyWith(
                    side: WidgetStateProperty.resolveWith((s) =>
                        s.contains(WidgetState.focused)
                            ? const BorderSide(color: kGold, width: 3)
                            : BorderSide.none),
                  ),
                ),
              ),
            ]),
          ),
        ]),
      );
}
