# MauriExplorerAr
Explorador de archivos para móvil y Android TV. Creado por Mauricio Flores.
Flutter, Riverpod, data/domain/ui, minSdk 24, MANAGE_EXTERNAL_STORAGE + SAF, tema oscuro 3D azul, foco D-pad visible, banner/leanback TV, FileProvider, intent filters SEND/SEND_MULTIPLE/VIEW.

## Fases
1. ✅ Explorador + visores (imagen, vídeo, audio, PDF, texto/editor, APK info/instalar), inicio por categorías, breadcrumb, lista/cuadrícula, orden/filtros/ocultos, copiar/mover/renombrar/eliminar-papelera/crear/propiedades/favoritos/selección múltiple, recibir compartidos, compartir Android + hoja PasaArchivos (envío en fase 4).
2. ⏳ Descompresor/compresor ZIP/RAR/7z/TAR/GZ + búsqueda global con menú completo en pulsación larga.
3. ⏳ Navegador web interno con pestañas/descargas.
4. ⏳ Red/PasaArchivos (local QR/código + Cloudflare Worker señalización/relay), HTTP/FTP local, SMB/FTP/SFTP/WebDAV.
5. ⏳ Ajustes TV completos (PiP, subtítulos, gestos, etc.).

## Señalización por internet (patrón para futuras apps)
Ruta principal: **https://pasa.jerezflix.com** (hosting ServerByt de Mauricio) por **sondeo HTTPS** (long-poll, sin WebSocket: funciona en hosting compartido). Reserva: Cloudflare (5 rutas Pages/workers.dev) por WebSocket, como siempre. Motivo: las operadoras españolas bloquean por IP rangos de Cloudflare en ventana de partido. Protocolo de sondeo: `GET /api/health`, `POST /api/rooms`, `GET /api/ice`, `POST /api/rooms/{code}/join|send|leave`, `GET /api/rooms/{code}/poll?cid&token&since=N`; mensajes idénticos a los del WebSocket (peer-joined, offer, answer, ice, peer-left, peer-closing), relay dirigido con `to`/`from`, capacidad 1 host + 4 guests. Cliente reutilizable en `lib/data/poll_signaling.dart` (`PollSignaling` + `WsSignaling` tras la interfaz `SignalingTransport`); rutas y escaneo de invitado en `PasaRoutes` (lib/ui/network.dart): el anfitrión crea la sala por la primera ruta viva y el enlace compartido lleva esa ruta; el invitado escanea rutas (6 s sin anfitrión → siguiente). Pruebas: `test/poll_signaling_test.dart` (mock en memoria) y `test/mock_poll_server.js`.

Compilar: `flutter pub get && flutter build apk --debug` o workflow de GitHub Actions incluido.

Proyecto separado de MauriMusic: repo, código y firma propios. Workflow propio en .github/workflows/build.yml (Flutter, APK arm64 debug).
