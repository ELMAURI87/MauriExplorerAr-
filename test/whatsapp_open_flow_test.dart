// Prueba de regresión v2.0.27: flujo notificación -> diálogo.
//
// Fallo de Mauricio en v2.0.26: al tocar el aviso de una descarga
// de WhatsApp, «lo único que hace es abrir MauriExplorerAr» — no
// preguntaba dónde guardar. Causa: el extra de apertura solo se
// consumía en onNewIntent y en una comprobación única del
// arranque; con la actividad recreada nadie lo consumía y la
// notificación ni siquiera señalaba el archivo pendiente.
//
// Aquí se prueba el contrato nuevo: petición con archivo -> la
// pantalla abre directamente el diálogo de guardar de ese
// archivo; petición sin archivo -> lista de pendientes con botón
// «Guardar en…»; cerrar con «Ahora no» deja el pendiente sin
// tratar. La parte nativa (extra -> petición guardada con
// secuencia -> pull) la cubre resolveWaOpenPaths en
// whatsapp_watch_test.dart.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mauriexplorer/data/whatsapp_watch.dart';
import 'package:mauriexplorer/domain/whatsapp_watch.dart';
import 'package:mauriexplorer/ui/whatsapp_watch.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tmp;
  late File doc;
  late File foto;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('wa_open_flow');
    doc = await File('${tmp.path}/contrato.pdf').writeAsBytes([1, 2, 3]);
    foto = await File('${tmp.path}/foto.jpg').writeAsBytes([4, 5]);

    // Canales nativos simulados: permiso concedido y sin petición
    // de apertura guardada (la pantalla recibe la suya por
    // constructor, como hace el manejador global).
    const native = MethodChannel('mauriexplorer/native');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(native, (call) async {
      switch (call.method) {
        case 'hasAllFiles':
          return true;
        case 'waTakeOpenRequest':
          return null;
        default:
          return null;
      }
    });

    final wa = WhatsAppWatch.instance;
    wa.pending
      ..clear()
      ..addAll([doc.path, foto.path]);
  });

  tearDown(() async {
    WhatsAppWatch.instance.pending.clear();
    WhatsAppWatch.instance.consumeOpenRequest();
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  // Bombeo acotado: el tema tiene animaciones decorativas y
  // pumpAndSettle podría no terminar nunca.
  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 12; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> pumpScreen(WidgetTester tester,
      {bool autoHandle = false, String? path}) async {
    await tester.pumpWidget(MaterialApp(
      home: WhatsAppWatchScreen(autoHandle: autoHandle, autoHandlePath: path),
    ));
    await settle(tester);
  }

  testWidgets('petición con archivo abre el diálogo de ese archivo',
      (tester) async {
    await pumpScreen(tester, autoHandle: true, path: foto.path);

    // El diálogo de guardar aparece solo, para el archivo señalado
    // (foto.jpg), no para el primero de la lista.
    expect(find.text('Archivo nuevo de WhatsApp'), findsOneWidget);
    expect(find.text('foto.jpg'), findsWidgets);
    expect(find.text('Elegir carpeta…'), findsOneWidget);
    expect(find.text('Dejar donde está'), findsOneWidget);
    // Solo el diálogo del archivo señalado dice cuántos quedan.
    expect(find.textContaining('quedan 2'), findsOneWidget);
  });

  testWidgets('«Ahora no» deja el pendiente sin tratar', (tester) async {
    await pumpScreen(tester, autoHandle: true, path: doc.path);
    expect(find.text('Archivo nuevo de WhatsApp'), findsOneWidget);

    await tester.tap(find.text('Ahora no'));
    await settle(tester);

    // El diálogo se cierra y el archivo sigue pendiente, visible
    // en la lista con su botón «Guardar en…».
    expect(find.text('Archivo nuevo de WhatsApp'), findsNothing);
    expect(WhatsAppWatch.instance.pending, contains(doc.path));
    expect(find.text('Guardar en…'), findsWidgets);
  });

  testWidgets('petición sin archivo muestra la lista, sin diálogo',
      (tester) async {
    await pumpScreen(tester, autoHandle: true);

    expect(find.text('Archivo nuevo de WhatsApp'), findsNothing);
    // SectionTitle muestra el título en mayúsculas.
    expect(find.text('ESPERANDO DÓNDE GUARDARLOS'), findsOneWidget);
    expect(find.text('contrato.pdf'), findsOneWidget);
    expect(find.text('foto.jpg'), findsOneWidget);
    // Un botón «Guardar en…» por archivo pendiente.
    expect(find.text('Guardar en…'), findsNWidgets(2));
  });

  testWidgets('tocar «Guardar en…» de la lista abre su diálogo',
      (tester) async {
    await pumpScreen(tester);
    await tester.tap(find.text('Guardar en…').first);
    await settle(tester);

    expect(find.text('Archivo nuevo de WhatsApp'), findsOneWidget);
    expect(find.text('Elegir carpeta…'), findsOneWidget);
  });

  testWidgets('petición en vivo con la sección abierta abre el diálogo',
      (tester) async {
    await pumpScreen(tester);
    expect(find.text('Archivo nuevo de WhatsApp'), findsNothing);

    // Llega la petición del toque en la notificación.
    WhatsAppWatch.instance.openRequest.value =
        WaOpenRequest(7, doc.path);
    await settle(tester);

    expect(find.text('Archivo nuevo de WhatsApp'), findsOneWidget);
    expect(find.textContaining('Documento PDF'), findsWidgets);
  });
}
