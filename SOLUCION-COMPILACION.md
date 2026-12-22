# MauriExplorerAr — cómo compilar (registro para no tardar)

Proyecto separado de MauriMusic, creado desde cero con replica-skill.
Código local: `~/workspace/mauriexplorer/app/`
Repo GitHub: **ELMAURI87/MauriExplorerAr-** (ojo: con guión final), rama `main`, público.
No compila en la VM (daemon de Gradle bloqueado): compila en GitHub Actions.

## Acceso (una sola vez, ya hecho)
- Token fine-grained de Mauricio con el repo `MauriExplorerAr-` seleccionado y
  permisos **Contents: Read and write**, **Actions: Read and write** y
  **Workflows: Read and write** (Workflows es imprescindible para subir
  `.github/workflows/build.yml`; sin él, 403).
- El token se pega SOLO en el enlace seguro del conector `custom.github`
  (provider github, api_key, bearer_header, hosts api.github.com y
  uploads.github.com, reconnect true). Nunca en el chat ni en archivos.
- Helper sin exponer el token:
  `python3 ~/workspace/custom-connectors/custom.github/bin/gh.py api GET /repos/ELMAURI87/MauriExplorerAr-`
  El cuerpo de las peticiones va en un archivo JSON pasado como argumento.
  La respuesta viene envuelta en `{"status":…, "body":…}`.

## Workflow (ya en el repo)
`.github/workflows/build.yml`: checkout, JDK 17 (temurin), Flutter stable,
`flutter pub get`, `flutter build apk --release --split-per-abi` (desde
v2.0.29; antes `--debug`, que salía depurable), artefacto
`app` con `app-arm64-v8a-release.apk`. Se dispara con push y manual; los push
por API no siempre disparan: lanzar manual tras subir.

## Procedimiento exacto de cada compilación
1. Subir cambios por API git: blobs → tree (con `base_tree` del HEAD) →
   commit → PATCH ref `heads/main`. Excluir `.dart_tool`, `.idea`, `build`,
   `local.properties`, `*.iml`. (Script usado: `/tmp/push.py`, recreable con
   este patrón; 44 archivos, ~1 min.)
2. Lanzar: `POST /repos/ELMAURI87/MauriExplorerAr-/actions/workflows/build.yml/dispatches`
   con cuerpo `{"ref":"main"}`.
3. Esperar el run: `GET /actions/runs?per_page=3` y luego
   `GET /actions/runs/<id>` hasta `completed`. Tarda unos 5-8 min.
4. Si falla: `GET /actions/runs/<id>/jobs`, descargar log con
   `gh.py download /repos/ELMAURI87/MauriExplorerAr-/actions/jobs/<job_id>/logs /tmp/build.log`
   y leer el final (ahí va el error real).
5. Descargar artefacto: `GET /actions/runs/<id>/artifacts`, luego
   `gh.py download /repos/ELMAURI87/MauriExplorerAr-/actions/artifacts/<id>/zip <zip>`,
   descomprimir la APK.
6. Verificar: tamaño, MD5, badging (paquete `com.mauridev.mauriexplorer`,
   versionName/Code, minSdk 24, leanback-launchable, banner) y firma.
7. Copiar a `~/workspace/your_files/MauriExplorerAr-v<versión>.apk`, subirla,
   entregar URL directa desnuda en su propia línea + adjunto, con caducidad
   y aviso de que cualquiera con el enlace puede abrirla. Verificar que la
   URL está realmente en el texto antes de enviar.
8. Actualizar el espacio MauriExplorer (slug `mauriexplorer`) y guardar copia
   del proyecto.

## Firma estable — REGLA OBLIGATORIA (pedida por Mauricio 2026-12-12)
La firma debe ser SIEMPRE la misma en cada compilación, para instalar cada
versión encima de la anterior sin desinstalar y sin perder datos.
- Keystore propio del proyecto: `android/app/mauriexplorer.jks`
  (alias mauriexplorer, CN=Mauricio Flores, válido hasta 2054), guardado
  EN EL REPO y en local. Huella SHA-256 del certificado:
  `7d4e38668d785c4283e0931a1bb376a75b3a2386d8bd95a7a6e46210e1378ac7`.
- `android/app/build.gradle.kts` lo usa en debug Y release
  (`signingConfigs.mauri`). Nunca usar la firma debug del runner de
  GitHub Actions: cambia en cada máquina y obliga a desinstalar.
- El workflow lleva un paso guardián antes de compilar: si falta el
  keystore o el gradle no lo referencia, el build FALLA en vez de salir
  con otra firma.
- Al verificar cada APK: `apksigner verify --print-certs` debe dar
  CN=Mauricio Flores y la huella de arriba. Si difiere, no entregar.
- No regenerar ni sustituir el keystore jamás; si se perdiera, habría
  que desinstalar una vez más. La v1.0.0 salió con firma del runner, así
  que el salto v1 → v2 exigió desinstalar una sola vez; desde v2.0.0
  todas comparten esta firma y se instalan encima conservando datos.

## Problemas ya resueltos (no repetir)
- Repo creado con guión final `MauriExplorerAr-`: buscarlo sin guión da 404.
- Sin permiso Workflows, subir `build.yml` da 403 aunque Contents funcione.
- El token fine-grained no puede crear repos (403): el repo lo crea Mauricio
  en https://github.com/new y el token se edita en
  https://github.com/settings/tokens?type=beta
- `flutter_webrtc 0.12` compila contra android-31 y rompe el build con las
  dependencias actuales (exigen compileSdk ≥34): usar versión reciente.
- Mensajes que prometen enlace seguro o URL de descarga sin llevarlos en el
  texto: verificar siempre el texto compuesto antes de enviar.

## v2.0.1 (2026-12-12) — correcciones tras prueba en teléfono de Mauricio
- LOCAL solo almacenamiento real: tarjeta almacenamiento + LIMPIAR,
  Almacenamiento, Descargas, SD/USB (sin unidad: aviso, no abre raíz) y
  Papelera. Fuera Imágenes/Audio/Vídeos/Documentos/Comprimidos/Recientes/
  Aplicaciones de LOCAL (viven solo en BIBLIOTECA).
- BIBLIOTECA funcional: método nativo `mediaFiles` en MainActivity.kt
  (canal `mauriexplorer/native`, hilo de fondo) que consulta MediaStore
  por tipo (images/video/audio/documents/apk/compressed/recent), rutas
  reales, fecha descendente, límite 800. ExplorerScreen lo usa con
  `libraryKind`; si MediaStore devuelve vacío, escaneo acotado de carpetas
  conocidas (DCIM, Pictures, Movies, Music, Download, Documents, WhatsApp/
  Telegram Media) saltando Android/data, Android/obb y ocultas, con error
  por carpeta sin abortar todo. Estados visibles: «Buscando en tu
  biblioteca…», contador + fuente (MediaStore/carpetas), vacío/error con
  Reintentar y Conceder permiso (`requestMediaPermissions` + todos los
  archivos). Recientes = últimos archivos reales de MediaStore.Files.
  Antes: escaneo recursivo de todo /storage/emulated/0 que se abortaba/
  eternizaba y la biblioteca salía vacía.
- RED funcional: la pestaña muestra directamente todas las opciones
  (`NetworkOptions` en network.dart: PasaArchivos local, Internet,
  Servidores HTTP/FTP, Cliente FTP, Cliente WebDAV, SFTP/SMB, Recibidos),
  cada una abre su pantalla al tocar y con D-pad. ElectricTap usa InkWell
  con `canRequestFocus:false` (toque fiable, sin doble activación D-pad).
  Errores de servidor local/FTP visibles con Reintentar (lastError en
  LocalNode/_FtpServer); SFTP/SMB honesto con botones que abren FTP,
  WebDAV o PasaArchivos local; compartir desde el explorador abre
  PasaArchivos real (ya no «llega en la fase 4»).
- Versión 2.0.1+3. Firma: la misma estable de siempre (keystore
  `android/app/mauriexplorer.jks` en repo, CN=Mauricio Flores, huella
  7d4e3866…78ac7, debug+release, guardián en workflow). No tocar el
  keystore jamás: cada versión se instala encima sin perder datos.

## v2.0.2 (2026-12-12) — color de carpetas
- Carpetas en lima eléctrico `kFolder` (0xFFB6FF00), color único que ningún tipo de archivo usa (antes ámbar, parecido al naranja de comprimidos). Aplicado en FileIcon3D y en iconos de carpeta de comprimidos/red/búsqueda. Misma firma estable.
- Papelera funcional: eliminar mueve a `.MauriExplorerAr/Papelera` guardando origen en `.meta/*.json`; restaurar a su carpeta, eliminar definitivo y vaciar con confirmación; estado vacío explicado sin botones inútiles.
- Red > Servidor para explorar: carpetas compartidas elegidas por Mauricio, solo lectura o lectura/escritura (subir/borrar), PIN opcional con cookie, QR y dirección local, encender/apagar; rutas confinadas a las carpetas compartidas (sin `..`).
- Servidor explorable también por internet: sala con código en el Worker Cloudflare de PasaArchivos (señalización), WebRTC directo y relay TURN si la red bloquea; la app indica la ruta. Solo carpetas compartidas, PIN y lectura/escritura igual que en local.

## v2.0.3 (2026-12-12) — brillo de carpetas
- Carpetas en lima suave/apagado `kFolder` (0xFF7FA845) en vez del lima
  eléctrico brillante 0xFFB6FF00 de v2.0.2 (Mauricio: muy brillante).
  Sigue siendo color único: ningún tipo de archivo lo usa (audio verde
  0xFF00E676, APK verde Android 0xFF3DDC84). Misma firma estable.
- Inicio: tarjeta de almacenamiento interno arriba y debajo la tarjeta
  LOCAL/BIBLIOTECA/RED. Atrás/deslizar atrás en inicio abre diálogo
  «¿Deseas salir de la aplicación?» (Cancelar/Salir) en vez de cerrar
  de una vez (PopScope en HomeScreen).

## v2.0.4 (2026-12-12) — copiar/compartir enlace del servidor
- Red > Servidor para explorar: botones Copiar y Compartir junto a la
  dirección WiFi local (copia la URL; comparte texto con la URL) y junto
  al código de sala por internet (copia el código; comparte texto con
  instrucciones y código). Misma firma estable.

## v2.0.5 (2026-12-12) — segundo plano real
- Servicio en primer plano nativo `KeepAliveService.kt` (tipo dataSync,
  notificación persistente «MauriExplorerAr activo en segundo plano»,
  wake lock parcial solo mientras activo). Antes el manifest declaraba
  FOREGROUND_SERVICE pero no había servicio: Android podía matar los
  servidores Dart al salir de la app.
- Dart `lib/data/keep_alive.dart`: cuenta servidores encendidos
  (LocalNode explorable/HTTP/PasaArchivos local, FTP, PasaArchivos
  internet y explorar por internet); arranca el servicio con el primero
  y lo para al apagarse el último. Al arrancar pide POST_NOTIFICATIONS
  si falta (Android 13+).
- Tarjeta «Mantener activa en segundo plano» en Servidor para explorar
  y Servidores locales: comprueba la exención de optimización de
  batería, muestra el estado y abre
  ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS si falta (se refresca al
  volver del ajuste). Permisos nuevos: FOREGROUND_SERVICE_DATA_SYNC y
  REQUEST_IGNORE_BATTERY_OPTIMIZATIONS. Misma firma estable.

## v2.0.6 (2026-12-12) — segundo plano + atrás a Local + menús
- Incluye la v2.0.5 preparada (servicio en primer plano KeepAliveService,
  wake lock mientras haya servidor, tarjeta de exención de batería).
- Atrás/deslizar en BIBLIOTECA o RED lleva a LOCAL en vez de salir;
  en LOCAL sigue preguntando «¿Deseas salir de la aplicación?».
- Organizar por tipo: botón en la carpeta actual, crea Imágenes/Vídeos/Audio/Documentos/APK/Comprimidos/Otros según existan, confirmación con conteos, progreso, sin tocar subcarpetas ni sobrescribir (renombra si choca), deshacer desde el aviso. Registro persistente de la última organización (origen/destino en store.json) y botón «Restablecer organización» que devuelve cada archivo a su sitio, con confirmación y aviso de los que ya no estén.
- Menús renovados: ElectricMenuSheet/ElectricMenuItem en theme.dart
  (cristal eléctrico 3D, asa, título, separador luminoso, icono esfera,
  descarga al tocar, foco D-pad visible) en explorador, búsqueda y
  compartir; bottomSheet/popupMenu/listTileTheme globales a juego.
  Misma firma estable de siempre.

## v2.0.7 (2026-12-12) — Recientes en Local
- Tarjeta «Recientes» también en la pestaña LOCAL (junto a
  Almacenamiento/Descargas/SD-USB/Papelera), abriendo los últimos
  archivos reales vía MediaStore (kind 'recent'), igual que en
  BIBLIOTECA. Misma firma estable de siempre.

## v2.0.8 (2026-12-12) — miniaturas reales
- Miniaturas reales en lista/cuadrícula y búsqueda: fotograma de vídeo
  (ThumbnailUtils/MediaMetadataRetriever, con insignia play), primera
  página de PDF (PdfRenderer), miniatura incrustada de documentos
  Office/ODF/EPUB (docProps/thumbnail, Thumbnails/, portada), carátula
  de audio e icono de APK. Método nativo `thumbnail` en MainActivity.kt
  con caché JPEG en disco (cacheDir/thumbs, clave ruta+fecha+tamaño);
  widget FileThumb (lib/ui/thumb.dart) con caché en memoria y máximo
  4 generaciones simultáneas. Sin miniatura: icono 3D de siempre.
  Misma firma estable.
- Fluidez (misma v2.0.8): fondo eléctrico a ~20 fps con menos
  partículas y sin blur por partícula, listas/cuadrícula con
  cacheExtent y RepaintBoundary por fila, caché de imágenes ampliada
  (400 / 96 MB), stat de biblioteca en isolate (compute) y miniaturas
  con caché memoria+disco y máximo 4 generaciones simultáneas.

## v2.0.9 (2026-12-12) — barra de selección múltiple
- Al seleccionar varios (49 en la prueba de Mauricio) solo salía el
  contador y una X: no había botones. Ahora barra completa y visible
  `SelectionActionBar`/`SelAction` en theme.dart (botones con etiqueta,
  scroll horizontal, foco D-pad dorado en TV) en explorador y
  BIBLIOTECA (misma ExplorerScreen) y en búsqueda: Eliminar a papelera
  (con confirmación), Copiar, Mover, Compartir, Comprimir, Renombrar
  (si uno), Propiedades (resumen con tamaño total si varios) y
  Seleccionar todo. En Papelera: Restaurar, Eliminar definitivo,
  Seleccionar todo y Propiedades. Portapapeles con barra propia
  «Pegar aquí». Cuadrícula: tocar también marca/desmarca en selección.
  Misma firma estable de siempre.

## v2.0.10 (2026-12-12) — pulsación larga selecciona
- Pulsación larga en explorador/BIBLIOTECA/Recientes/búsqueda solo
  selecciona el elemento (antes seleccionaba y abría además la hoja
  de menú, que salía vacía y había que dar atrás). El menú completo
  sigue en el botón ⋮ de cada fila y también en cuadrícula.
  Misma firma estable de siempre.

## v2.0.11 (2026-12-12) — hoja inferior vacía eliminada
- La hoja de menú/compartir salía vacía tapando la lista (Flexible +
  ListView shrinkWrap en Column mínima). ElectricMenuSheet ahora usa
  ConstrainedBox + SingleChildScrollView + Column, altura determinista.
- Al elegir una opción se espera a que la hoja se cierre antes de abrir
  diálogo u otra hoja, para no dejar rutas vacías. Misma firma estable.

## v2.0.12 (2026-12-12) — Compartir como diálogo
- Compartir seguía en blanco en v2.0.11 pese al parche de altura de la
  hoja. Cambio de enfoque: showShareSheet (network.dart) ahora es un
  AlertDialog Material sencillo con dos FilledButton (PasaArchivos /
  Compartir de Android) y Cancelar, sin ElectricMenuSheet/ElectricTap.
  explorer.dart delega en showShareSheet; búsqueda ya lo usaba.
  Misma firma estable de siempre.

## v2.0.13 (2026-12-12) — navegación de destino en Mover/Copiar
- Fallo: Mover/Copiar del explorador usaba un portapapeles local a la
  pantalla; al entrar en una subcarpeta (nueva ExplorerScreen) se
  perdía, en BIBLIOTECA pegaba siempre en Descargas y no había forma
  de llegar a SD/USB. Ahora Copiar/Mover abre el selector de destino
  completo (igual que búsqueda) con progreso y errores por elemento.
- Selector de carpeta (pickFolder) rehecho: raíces Interno/SD-USB/
  Descargas (Native.volumes + escaneo de /storage), migas de pan con
  etiqueta de unidad, botón Subir visible, atrás sube un nivel antes
  de salir, crear carpeta, estado de error con Reintentar y bloqueo
  de destinos dentro de lo movido/copiado (exclude).
- Misma navegación en el selector de archivos de Red (pickFiles) y
  en el explorador (raíces + Subir + migas con etiqueta; atrás vuelve
  a la carpeta inicial antes de salir).
- Comprimir permite cambiar el destino con el selector (antes fijo).
- copyEntity/moveEntity: protección contra copiar/mover una carpeta
  dentro de sí misma, nombre único correcto con puntos, mover a la
  misma carpeta es no-op, colisión al mover renombra en vez de fallar.
- Renombrar/crear con errores visibles (antes podían fallar en
  silencio o lanzar excepción). Misma firma estable de siempre.

## v2.0.14 (2026-12-12) — auditoría completa (método dogfood adaptado)
- Incluye v2.0.13 (Mover/Copiar con selector completo; nunca se
  entregó por separado) más la auditoría de toda la app con la skill
  dogfood de skills.sh (sin emulador en la VM: método adaptado con
  mapa, pistas por flujo y registro por severidad; informe en
  replica/auditoria-v2.0.13.md).
- Explorador: renombrar ya no sobrescribe (pregunta nombre único) ni
  acepta rutas; la selección se limpia al cambiar de carpeta y se
  poda; cargas con token de generación; visores desde lo visible con
  índice protegido; Favoritos con pantalla propia (LOCAL y
  BIBLIOTECA) y rutas actualizadas al renombrar/mover; atrás ya no
  rebota a la subcarpeta; lista vuelve arriba al cambiar de carpeta;
  límite de 800 en Biblioteca etiquetado; error de MediaStore no se
  queda pegado tras el respaldo; copiar/mover cancelable por trozos
  conservando lo pendiente; menú ⋮ con alcance etiquetado y el mismo
  Eliminar con confirmación que la barra; pulsación larga alterna
  selección; tecla MENU abre el menú; foco inicial no destructivo en
  la barra y primer ítem del menú con foco; papelera reconocida
  dentro de carpetas eliminadas (Restaurar dentro), .meta oculto y
  no operable, restaurar/vaciar con conteo de errores, origen en
  sidecar si el metadato falla y aviso si no se pudo guardar.
- Raíz primaria real (Native.volumes) para Store, papelera,
  Descargas y carpetas conocidas (antes fijo emulated/0).
- Visores: vídeo con error visible y Abrir con, −10/+10 s; audio con
  estado real y slider acotado; imagen con errorBuilder, dispose y
  anterior/siguiente; PDF sin setState tras dispose y páginas con
  botones; texto grande en solo lectura parcial; APK sin refetch.
- Comprimidos/búsqueda/navegador/red: ver informe de auditoría
  (streaming, reintentos de contraseña, índice por unidades,
  descargas .part saneadas, atrás web, FTP sin anónimo, servicios
  locales por interruptor con PIN, Range/206, bloqueo de PIN tras
  5 intentos, confirmación al salir con transferencia en curso).
- Misma firma estable de siempre. Pendientes honestos: listener de
  descargas de plataforma/blob y selector de archivos web en el
  navegador, RAR/7z internos, motores SFTP/SMB, PiP/subtítulos.

## v2.0.15 (2026-12-12) — Favoritos no mostraba nada
- Causa raíz: cada ExplorerScreen guardaba su propia copia del
  conjunto de favoritos leída al abrirse y al marcar escribía esa
  copia entera en store.json; como cada carpeta es una pantalla nueva
  apilada, marcar en una borraba lo marcado en otra abierta debajo y
  Favoritos salía vacío. Además el guardado del store era
  writeAsString directo sin serializar: dos guardados a la vez (la
  caché del índice de búsqueda y un favorito) podían truncarlo.
- Corrección: clase `Favorites` en services.dart con estado único
  compartido (ValueNotifier) para todas las pantallas; toda operación
  (toggle/addAll/removeAll/remap/pruneMissing) relee el estado
  guardado vía `Store.update` serializado y aplica solo su cambio;
  `Store.save` ahora es atómico (temporal + renombrar) y serializado.
  Rutas normalizadas (normPath) y migración de claves antiguas
  (favorites/favoritos → favs).
- UI: botón estrella visible en cada fila y en cuadrícula (antes solo
  en el menú ⋮, sin aviso al guardar); aviso «Añadido a favoritos ⭐» /
  «Quitado de favoritos»; acción Favoritos en la barra de selección
  múltiple; menú ⋮ con «Añadir a favoritos»; búsqueda también puede
  marcar favoritos y muestra la estrella (antes no podía).
- Pantalla Favoritos: contador, estado vacío propio con instrucciones
  y botón Explorar almacenamiento; los favoritos cuya ruta ya no
  existe se cuentan y se pueden Limpiar (antes desaparecían en
  silencio y la lista salía vacía sin explicación).
- El favorito sigue al archivo al renombrar, mover, organizar/
  restablecer, mandar a la Papelera y restaurar (remap con estado
  fresco en explorador y búsqueda); al vaciar la Papelera o eliminar
  definitivo se quita. Misma firma estable de siempre.

## v2.0.17 (2026-12-13) — menú ⋮ con las opciones de cada elemento
- Petición de Mauricio: el menú emergente de los tres puntitos debe
  mostrar las opciones que corresponden a cada elemento. Auditoría:
  el menú era una lista genérica igual para todo («Abrir con…» también
  en carpetas, comprimidos con un solo «Extraer…» que no extraía,
  APK sin Instalar, carpetas sin Organizar por tipo, sin opción
  Seleccionar en el explorador, «Abrir» en la Papelera para archivos,
  y si había selección activa el menú actuaba sobre los seleccionados
  aunque tocaras el ⋮ de otro elemento: título de uno, acciones de
  otros).
- Menú rehecho por tipo y contexto (explorador y búsqueda, misma
  lógica): carpeta (Abrir carpeta, Organizar por tipo de esa carpeta
  vía `_organizeIn`), comprimido (Explorar comprimido + Extraer aquí /
  en carpeta nueva / en otra ruta, extracción directa nueva
  `extractArchiveTo` en archives.dart con contraseña y progreso),
  APK (Instalar + Información y permisos), imagen/vídeo/audio/PDF
  (Abrir/Reproducir con su visor + Abrir con…), archivo (Abrir, Abrir
  con…), y comunes: Copiar/Mover a…, Compartir, Comprimir a ZIP,
  Renombrar, Favoritos, Seleccionar/Quitar de la selección, Ir a su
  carpeta (solo si no estás ya en ella), Propiedades y Eliminar
  (papelera) al final en rojo. Papelera: Ver contenido (carpetas),
  Restaurar a su carpeta, Propiedades, Eliminar definitivo.
  Selección múltiple: título «N elementos seleccionados» y alcance
  correcto (solo actúa sobre la selección si el elemento tocado
  forma parte de ella). Menú de búsqueda con foco inicial para D-pad
  en TV. Misma firma estable de siempre.

## v2.0.16 (2026-12-12) — botón Menú principal en el navegador
- Petición de Mauricio: tras navegar por muchas páginas, para volver
  al menú principal había que pulsar atrás página a página. Ahora el
  navegador lleva un botón «Menú principal» siempre visible en la
  barra superior (ElectricTap + card3d, foco D-pad en TV) que sale
  directamente a la pantalla principal (popUntil primera ruta).
  También en el menú ⋮ («Menú principal de la app»); la opción
  anterior pasa a llamarse «Página de inicio del navegador».
- Las pestañas se conservan: sesión (URLs, pestaña actual y modo
  escritorio) guardada en Store (`browserSession`) al cambiar de
  pestaña, abrir/cerrar, cargar página y salir; al reentrar en el
  navegador se restauran las pestañas (máx. 10). La flecha atrás
  sigue deshaciendo el historial web como antes.
- Si hay descargas en curso, el botón avisa antes de salir (al salir
  se cancelan) con «Seguir aquí» / «Salir». Misma firma estable.
- Orden por defecto en el explorador: fecha descendente (más
  recientes primero, carpetas primero como siempre) al entrar en
  cualquier carpeta, BIBLIOTECA y Favoritos incluidos; los
  selectores de carpeta/archivos heredan el defecto vía listDir.
  Si Mauricio cambia el orden a mano (menú ⋮), su elección se guarda
  en Store (`sortMode`/`sortAsc`) y se respeta en todas las carpetas
  y al reabrir la app.
- LIMPIAR gana «Buscar duplicados» (lib/ui/duplicates.dart, dep
  crypto): menú LIMPIAR con Limpiar papelera/caché (lo de siempre) y
  Buscar duplicados. Detección fiable en isolate con progreso y
  cancelación: tamaño -> hash rápido cabecera+cola -> SHA-256
  completo; raíces Interno + SD/USB sin solapar, salta Papelera,
  .MauriExplorerAr y Android/data|obb; archivos vacíos excluidos.
  Grupos ordenados por espacio liberable; selección por fecha
  (conservar más reciente / más antiguo) o individual por casilla,
  con chip Más reciente/Más antiguo y abrir carpeta. Borrado a
  Papelera (trashEntity + Favorites.remap) o definitivo
  (deleteEntity + Favorites.removeAll), con confirmación (resumen
  de espacio, aviso si un grupo pierde todas sus copias) y progreso.

## v2.0.18 (2026-12-13) — menú ⋮ vacío y USB OTG no detectada
- Fallo 1 (captura de Mauricio): al pulsar los tres puntitos de un
  elemento en Descargas, la hoja del menú salía vacía (azul, sin
  opciones), el mismo patrón de hoja vacía de v2.0.10–v2.0.12. La
  hoja eléctrica (ElectricMenuSheet) no pinta su contenido en su
  teléfono pese a la corrección de altura de v2.0.11; los diálogos
  (Compartir v2.0.12, Eliminar, Renombrar) siempre han funcionado.
  Corrección: el menú ⋮ pasa a diálogo (showItemMenuDialog en
  theme.dart, opciones como datos MenuOption, altura explícita,
  lista desplazable, foco inicial no destructivo para D-pad). Si la
  construcción de opciones fallara, el error se muestra dentro del
  propio menú y quedan Abrir/Propiedades; nunca una hoja vacía.
  Mismas opciones por tipo de v2.0.17 en explorador (Biblioteca,
  Recientes, Favoritos, Papelera incluidos) y búsqueda.
- Fallo 2: USB por puerto C (OTG) no detectada. Causa: los volúmenes
  solo se escaneaban de /storage al arrancar y Local solo miraba
  _vols[1]; conectar la memoria con la app abierta no refrescaba
  nada. Corrección: enumeración con StorageManager.storageVolumes
  (USB OTG incluido, nombre/estado/espacio) en MainActivity.kt,
  eventos en vivo por EventChannel mauriexplorer/volumes
  (StorageVolumeCallback + receptores de medios), Native.storageVolumes
  y Native.volumeEvents en services.dart; Local muestra una tarjeta
  por unidad extraíble con nombre y espacio libre, y explorador,
  selector Mover/Copiar y selector de Red refrescan sus raíces al
  conectar/desconectar sin reiniciar. Si una unidad no se puede leer
  directamente, la tarjeta pide la concesión SAF del sistema
  (createOpenDocumentTreeIntent, permiso persistente).
- Misma firma estable de siempre.

## v2.0.19 (2026-12-13) — servidor explorable persistente
- Petición de Mauricio (confirmó v2.0.18 excelente: menú ⋮ y USB
  OTG funcionan): con el interruptor del servidor explorable
  encendido, el servidor se mantiene activo siempre aunque cierre
  la app, mostrando un icono de actividad en segundo plano.
- Causa de que antes muriera al cerrar: el motor Flutter lo creaba
  la actividad y al deslizar fuera de recientes se destruían
  actividad y motor (LocalNode vive en Dart); el servicio en primer
  plano de v2.0.5 mantenía el proceso pero sin motor no había
  servidor. Corrección: motor en caché creado en MauriApplication
  (FlutterEngineCache, entrypoint ejecutado en la Application),
  MainActivity fina con provideFlutterEngine +
  shouldDestroyEngineWithHost=false, y canales nativos movidos a
  NativeBridge (registrados desde la Application, funcionan sin
  pantalla; las operaciones de actividad usan referencia débil).
- KeepAliveService rehecho: START_STICKY, onTaskRemoved no detiene
  nada, notificación persistente con estado vivo (dirección,
  carpetas, conexiones en curso, código de internet) y acciones
  Detener (canal mauriexplorer/server_control -> Dart apaga el
  servidor y guarda el interruptor) y Abrir la app. Solo se detiene
  con el interruptor o con Detener.
- Interruptor persistente: exploreConfig.on en el store y espejo
  nativo en SharedPreferences server_state. Al arrancar el proceso
  (abrir la app, resucitar tras un corte o reiniciar el teléfono)
  LocalNode.restoreExplore rearranca el servidor si quedó
  encendido, sin duplicar (start idempotente) y con aviso
  «reactivado automáticamente» en la pantalla. Vigilancia cada
  10 s del interruptor nativo por si Detener no llegó por el canal.
- Rearranque tras reinicio: BootReceiver (BOOT_COMPLETED +
  MY_PACKAGE_REPLACED, permiso RECEIVE_BOOT_COMPLETED) arranca el
  servicio si el interruptor quedó encendido; si Android lo
  impide, notificación para reactivarlo con un toque y la app lo
  reactiva al abrirse.
- Android 15: los servicios dataSync tienen límite de unas 6 h al
  día. Service.onTimeout sale de primer plano como exige el
  sistema, programa rearranque con alarma reloj a los 2 min
  (ServerRestartReceiver) y deja notificación «en pausa» para
  reactivar con un toque; la notificación refleja el estado al
  volver. PIN, carpetas y lectura/escritura intactos.
- Misma firma estable de siempre.

## v2.0.20 (2026-12-13) — vista previa en el servidor explorable
- Petición de Mauricio: la página del servidor explorable debe
  mostrar vista previa (miniaturas) para saber qué vídeo o imagen
  descarga antes de bajarlo, con aspecto profesional.
- Página web rehecha como galería (LocalNode._exploreDirPage /
  _exploreRootPage en network.dart): cuadrícula/lista conmutable
  (guardado en el navegador), buscador, ordenación por nombre/
  fecha/tamaño/tipo con sentido, migas de pan y contador. Cada
  elemento: miniatura real (imagen reducida con EXIF, fotograma de
  vídeo con duración y botón de reproducir, carátula de audio,
  primera página de PDF, icono de APK, miniatura incrustada de
  documentos) o icono SVG por tipo si no hay miniatura. Visor de
  imágenes con anterior/siguiente y teclado, vídeo/audio en modal
  con streaming por rangos (?view=1), PDF en el navegador,
  descargar en cada elemento y subir/borrar si hay escritura.
- Endpoints en el mismo confinamiento y PIN: ?thumb=1 (JPEG con
  caché y ETag, Native.thumbnail con caché en disco; nativo gana
  miniaturas de imagen y método mediaDuration), ?info=1 (JSON con
  duración, pedida perezosamente al verse la tarjeta), ?view=1
  (en línea con tipo correcto, Range/206, CSP sandbox + nosniff
  para que un archivo compartido no ejecute scripts en el origen).
- Explorar por internet (invitado en la app): el anfitrión responde
  'explore-thumb' con la miniatura en base64 y la duración; el
  invitado las pide bajo demanda y las muestra con insignia de
  reproducción y duración junto al tamaño. La lista del anfitrión
  incluye fecha de modificación.
- Misma firma estable de siempre.

## v2.0.21 (2026-12-13) — rotación automática de rutas por internet
- Mauricio reportó el mismo bloqueo de operadora en MauriExplorerAr
  (Red > PasaArchivos por internet y el modo internet del servidor
  explorable usan el mismo Worker de PasaArchivos).
- Clase PasaRoutes en network.dart: cinco rutas (pasa-archivos,
  mauri-archivos, pasaarchivos-mauri, mauri-pasaarchivos y
  workers.dev) con sonda /api/health y timeouts de 4 s; al crear
  sala, entrar y pedir /api/ice se prueba en orden (última ruta
  buena recordada en Store pasaRoute primero) y el WebSocket rota
  si no abre. Pantallas muestran «Ruta: …»; el QR/enlace usa la
  ruta que respondió. Misma firma estable de siempre.

## v2.0.22 (2026-12-13) — explorar por internet desde el navegador
- Petición de Mauricio: explorar sus carpetas compartidas desde fuera
  de su WiFi abriendo un enlace en el navegador, sin instalar nada.
- Anfitrión multi-invitado (InternetExploreScreen): señalización
  WS ?cid=&role=host|guest; por cada invitado (hasta 4) su propio
  RTCPeerConnection con canales 'explorar' y 'media' ordenados y
  oferta con 'to'=cid. Estado por invitado: pinOk, intentos PIN
  (bloqueo tras 5 fallos con explore-error y cierre de su sesión),
  transferencia y putDir propios. Invitados web y de app a la vez;
  contador de conectados en pantalla y en la notificación
  (LocalNode.internetGuests). Compatibilidad: invitado viejo v2.0.21
  (sin role ni 'to', espera la oferta) atendido igual — sus mensajes
  llegan por 'media' y el anfitrión los acepta; invitado nuevo contra
  anfitrión viejo (oferta sin 'from') responde sin 'to'.
- Mensajes nuevos: hello/hello-ok (write, pinRequired) y streaming
  por rangos explore-range → range-meta (size/mime/offset/length) +
  marcos binarios por 'media' (4B id BE + 8B offset BE + ≤64 KB) +
  range-done; contrapresión range-ack (pausa >4 MB sin confirmar);
  rangos solo con pinOk y confinados con _confinedReal; un rango
  nuevo con el mismo id cancela el anterior. Descarga/subida
  existentes sin cambios, por invitado.
- UI anfitrión: enlace web completo con la ruta que respondió
  (https://<ruta>/explorar.html#c=CODIGO) con QR propio, Copiar/
  Compartir del enlace («abre este enlace en cualquier navegador,
  estés en la red que estés»), QR de solo código aparte y contador
  de invitados. Galería local, servidor siempre activo v2.0.19,
  rotación de rutas v2.0.21, PIN/carpetas/escritura y créditos
  intactos.
- Verificación: flutter analyze y flutter test en el workflow
  (test/explore_range_test.dart simula el protocolo de rangos
  contra las funciones reales). Versión 2.0.22+2025. Misma firma
  estable de siempre.

## v2.0.23 (2026-12-13) — ruta principal pasa.jerezflix.com por sondeo
- Petición de Mauricio: su hosting ServerByt como ruta principal
  de señalización por HTTPS con sondeo (polling), Cloudflare de
  reserva (las operadoras bloquean rangos de Cloudflare en
  ventana de partido; jerezflix está fuera de esos rangos).
- PATRÓN PARA FUTURAS APPS: señalización principal en
  https://pasa.jerezflix.com por sondeo HTTPS (long-poll 15 s,
  sin WebSocket ni puertos: hosting compartido PHP), Cloudflare
  de reserva por WebSocket. Protocolo: GET /api/health,
  POST /api/rooms, GET /api/ice (proxificado a Cloudflare),
  POST /api/rooms/{code}/join {cid,role} -> joined con token y
  seq (409 host duplicado/sala llena, 410 caducada; capacidad
  1 host + 4 guests), POST .../send {cid,token,msg} (ping ->
  pong; servidor añade from=cid; con msg.to y type!=peer-closing
  solo a ese cid), GET .../poll?cid&token&since=N (mensajes con
  _seq, next, peers; caducada -> expired + room-expired; 401 ->
  reunirse con el mismo cid), POST .../leave. Los mensajes
  entrantes son los mismos JSON que por WebSocket.
- Cliente: lib/data/poll_signaling.dart (SignalingTransport,
  PollSignaling con HttpClient, reintentos x3 en send, reunión
  tras 401 conservando el punto de lectura, room-expired igual
  que por WS; WsSignaling envuelve el WebSocket de siempre sin
  cambiar su comportamiento). PasaRoutes gana kind (poll/ws):
  1) jerezflix (poll), 2) las 5 de Cloudflare (ws); sonda
  /api/health común. Anfitrión (PasaArchivos internet y servidor
  explorable): crea la sala y entra como host en la misma ruta
  (la sala vive en el servidor de esa ruta); el enlace/QR usa la
  ruta que respondió (con jerezflix:
  https://pasa.jerezflix.com/explorar.html#c=CODIGO) y «Ruta:
  jerezflix (sondeo)» visible. Invitado de app: escaneo de
  rutas como guest (6 s sin anfitrión -> leave y siguiente);
  si pega el enlace compartido, esa ruta se prueba primero
  (parseSharedInput). /api/ice desde la ruta de la sala.
  Relay dirigido to/from también en PasaArchivos internet.
  Galería, servidor siempre activo, PIN, rangos y multi-invitado
  intactos.
- Pruebas: test/poll_signaling_test.dart (mock en memoria en el
  propio test: join host+2 guests, offer/answer dirigidos,
  peer-closing broadcast, peer-left, 409/410, reunión tras 401,
  room-expired, signalShowsHost, parseSharedInput) y
  test/mock_poll_server.js (mismo mock en Node para local).
  PollSignaling verificado además en local contra el mock Node
  con Dart 3.5.4 (todas las comprobaciones en verde).
- Versión 2.0.23+2025. Misma firma estable de siempre.

## v2.0.25 (2026-12-15) — «Ocultar carpetas» en Descargas
- Petición de Mauricio: en Descargas la vista se muestra tal cual,
  con una opción para ocultar las carpetas; al marcarla solo se ven
  archivos y al desmarcarla las carpetas vuelven a mostrarse.
- Interruptor visible «Ocultar carpetas» en Descargas y sus
  subcarpetas (fila con Switch enfocable por D-pad + opción marcada
  en el menú ⋮ de la vista). Solo Descargas: fuera de ella no
  aparece ni afecta. Funciones puras en
  lib/domain/downloads_filter.dart (isDownloadsPath por raíces de
  unidades, visibleWithHideFolders, hiddenFolderCount).
- Con el filtro activo: solo archivos, aviso «N carpeta(s)
  oculta(s): no se han borrado», estado vacío propio si solo hay
  carpetas (botón Mostrar carpetas) y la búsqueda en la carpeta
  respeta el filtro. Las carpetas ocultas seleccionadas salen de la
  selección. Preferencia guardada (Store downloadsHideFolders) y
  recordada entre visitas. Orden fecha descendente intacto.
- Pruebas: test/downloads_filter_test.dart (filtro con mezcla,
  contador, detección de ruta Descargas/subcarpetas/otras unidades
  y persistencia de la preferencia en el Store).
- Versión 2.0.25+2027. Misma firma estable de siempre.

## v2.0.26 (2026-12-18) — «Vigilar descargas de WhatsApp»
- Petición de Mauricio: detectar cuándo descarga un archivo o
  documento de un chat de WhatsApp y que la app le pregunte dónde
  quiere guardarlo. WhatsApp guarda en su carpeta sin preguntar:
  se vigilan sus carpetas de medios (Android/media/com.whatsapp/
  WhatsApp/Media + Documents/Images/Video/Audio/Voice Notes/Gifs/
  Stickers, com.whatsapp.w4b y la ruta antigua WhatsApp/Media).
- Detección: FileObserver nativo (WhatsAppWatcher.kt, eventos por
  EventChannel mauriexplorer/whatsapp_events) + escaneo periódico
  en Dart como red de seguridad (20 s en reposo, 4 s con
  candidatos). Un archivo cuenta cuando su tamaño se estabiliza
  ≥3,5 s (descarga terminada); firma ruta|tamaño|fecha en registro
  de vistos persistente (Store waSeen, tope 4000): cada descarga
  se trata una sola vez. Primera activación: línea base (todo lo
  existente cuenta como visto). Tras reinicio del proceso solo
  cuenta lo posterior al último escaneo (waLastScanMs).
- Sin regla: notificación nativa «Archivo nuevo de WhatsApp» con
  acciones Guardar en… (abre la app: extra wa_open -> canal
  mauriexplorer/wa_control -> sección con diálogo) y Dejar donde
  está (WaDismissReceiver -> preferencias wa_dismissed -> Dart lo
  aplica). Diálogo en la app: nombre, tipo, tamaño, selector de
  carpeta completo (pickFolder), Mover/Copiar, «Recordar para
  este tipo» y «Aplicar a los N archivos». Varios pendientes:
  lista en la sección + «Guardar todos en…».
- Reglas por extensión (Store waRules): guardar sola en carpeta X
  moviendo o copiando, con notificación discreta; editables en la
  sección (cambiar carpeta, mover/copiar, volver a preguntar).
- Historial (Store waHistory, 100): origen, destino, fecha,
  movido/copiado/dejado; «Deshacer último movimiento» devuelve el
  archivo a WhatsApp si sigue en su destino y lo marca visto para
  no reavisar. Nunca se borra sin elección expresa; mover/copiar
  con moveEntity/copyEntity y Favorites.remap.
- Segundo plano: motivo KeepAlive «whatsapp» sobre la
  infraestructura v2.0.19 (motor en caché + servicio pegajoso);
  interruptor espejo nativo (wa_state/wa_on): BootReceiver y
  ServerRestartReceiver arrancan el servicio si el servidor O la
  vigilancia quedaron encendidos; el botón Detener del servidor
  ya no mata el servicio si la vigilancia sigue encendida.
  Sección visible en LOCAL (tarjeta con estado/pendientes) y en
  RED. Diálogos siempre, D-pad con Switch/segmentos/botones.
- Pruebas: test/whatsapp_watch_test.dart (detección una sola vez,
  firma nueva al cambiar tamaño, poda del registro, reglas,
  deshacer, carpetas w4b/antigua, filtros .nomedia/.thumbnails/
  temporales). Honestidad: la detección en su teléfono real la
  confirma Mauricio.
- Versión 2.0.26+2028. Misma firma estable de siempre.

## v2.0.27 (2026-12-18) — el aviso de WhatsApp abre el diálogo de guardar
- Fallo reportado por Mauricio en v2.0.26: al tocar el aviso de
  una descarga «lo único que hace es abrir MauriExplorerAr», sin
  preguntar dónde guardar. Causa raíz: el extra wa_open solo se
  consumía en onNewIntent y en una comprobación única del
  arranque (restore); con la actividad destruida (app cerrada de
  recientes con el proceso vivo por el servicio), tocar el aviso
  recreaba la actividad por onCreate, que nunca miraba el extra,
  y la petición se perdía. Además la notificación no señalaba
  qué archivo pendiente tratar y el oyente vivía en HomeScreen.
- Corrección (cambio de enfoque, no parche): la notificación
  lleva el archivo pendiente (extra wa_path); MainActivity
  consume el extra en onCreate y en onNewIntent y guarda la
  petición en NativeBridge con secuencia (recordWaOpen); Dart la
  recoge con pull (waTakeOpenRequest) al arrancar, al volver a
  primer plano y cuando el canal waOpen avisa — un mensaje de
  canal perdido ya no deja la petición en el aire. Manejador
  global en MauriApp (navigatorKey + observador de ciclo de
  vida): con la sección cerrada la abre con el diálogo del
  archivo señalado; con la sección abierta, ella atiende la
  petición sin apilar pantallas. Sin archivo señalado se abre
  la lista de pendientes (botón «Guardar en…» por archivo);
  los pendientes se muestran aunque la vigilancia esté apagada;
  «Ahora no» deja el pendiente sin tratar y el aviso se vuelve
  a publicar.
- Regresión: test/whatsapp_open_flow_test.dart (petición con
  archivo -> diálogo de ese archivo; sin archivo -> lista;
  «Ahora no» no trata el pendiente; petición en vivo con la
  sección abierta) y resolveWaOpenPaths en
  test/whatsapp_watch_test.dart.
- Versión 2.0.27+2029. Misma firma estable de siempre.

## v2.0.28 (2026-12-18) — abrir PDF desde WhatsApp con «Guardar en…»
- Petición de Mauricio: si toca un PDF en WhatsApp, le da a
  abrir, Android muestra el menú nativo «Abrir con» y elige
  MauriExplorerAr, la app debe detectar que es un PDF, abrirlo
  en su visor y tener la opción de guardar.
- Manifiesto: filtros VIEW explícitos por tipo (application/pdf
  primero; image/video/audio/text; comprimidos y APK; y */*
  para el resto, que ofrece guardar), esquemas content/file.
  La app aparece como «MauriExplorerAr» en el selector.
- Nativo (NativeBridge.recordIncomingIntent, consumido en
  onCreate y onNewIntent): VIEW copia el Uri por streaming a
  cacheDir/abiertos (el original de WhatsApp no se toca); SEND
  sigue copiando a Descargas/MauriExplorerAr/Recibidos. Nombre
  real y tamaño desde OpenableColumns, extensión desde el MIME
  si el nombre no la trae, nombre único sin sobrescribir. La
  petición se guarda con secuencia y Dart la recoge (pull:
  takeIncomingOpen) al arrancar, al volver a primer plano y
  cuando el canal mauriexplorer/incoming_control avisa — mismo
  patrón que v2.0.27, para no perder aperturas con la actividad
  destruida.
- Dart: lógica pura en lib/domain/incoming_open.dart
  (classifyIncoming por MIME/extensión, sanitizeIncomingName,
  uniqueFileName/planSaveCopy sin sobrescribir, routeIncoming)
  y manejador global en MauriApp (lib/ui/incoming_open.dart):
  un archivo mostrable abre su visor (PDF, imagen, vídeo,
  audio, texto, comprimido, APK); un desconocido abierto con
  VIEW ofrece el diálogo de guardar; compartidos múltiples o
  desconocidos quedan en Recibidos con aviso y botón Ver.
- Visores: el PDF abierto desde fuera lleva barra visible
  «Guardar en…» + «Compartir»; desde dentro, «Guardar una
  copia en…» en la barra superior. Imagen/vídeo/audio/texto
  externos ganan la misma acción (texto externo en solo
  lectura). Guardar: selector de carpeta completo
  (pickFolder), copia por streaming con progreso y cancelación,
  sufijo si el nombre ya existe (avisado, nunca sobrescribe en
  silencio) y confirmación con la ruta y «Abrir carpeta».
- Pruebas: test/incoming_open_test.dart (clasificación PDF por
  MIME/extensión, nombre seguro, colisión de nombres, rutas
  VIEW/SEND). Honestidad: la aparición en el menú de Android y
  el flujo desde WhatsApp los confirma Mauricio en su teléfono.
- Versión 2.0.28+2030. Misma firma estable de siempre.

## v2.0.29 (2026-12-20) — APK ya no depurable (hallazgo MauriAudit)
- El primer informe de MauriAudit marcó v2.0.28 como depurable
  (crítico, 47/100): el workflow compilaba `flutter build apk
  --debug`. Mauricio eligió corregir solo eso.
- Corrección: workflow a `--release` (artefacto
  `app-arm64-v8a-release.apk`), `isDebuggable = false` explícito en
  el buildType release de `android/app/build.gradle.kts` y paso
  guardián en el workflow que falla si falta esa línea. Sin cambios
  de comportamiento: el código no usa kDebugMode.
- Versión 2.0.29+2031 (versionCode 4031 en arm64). Misma firma
  estable de siempre: instala encima de v2.0.28 sin perder datos.
- Verificación con el motor de MauriAudit: el hallazgo depurable
  desaparece (puntuaciones antes/después en la entrega v2.0.29).

## v2.0.30 (2026-12-22) — USB puerto C no detectada + pantalla blanca al instalar APK
- Fallo 1 (captura de Mauricio, regresión del 2026-12-13 ya
  confirmado en v2.0.18): con una USB en el puerto C, LOCAL decía
  «SD / USB · Sin unidad externa» y al tocarla «No se detectó
  ninguna SD ni USB conectado». Causas en el código: el nativo
  saltaba volúmenes con `volumeDir(v)==null`
  (StorageVolume.directory puede ser null en algunos Android/OEM
  para USB OTG) y el escaneo de /storage solo corría si la lista
  estaba vacía, así que con el interno presente una USB montada
  en /storage/XXXX-XXXX que StorageManager no expone con ruta
  nunca se añadía; Dart filtraba `!primary && mounted`, así que
  una USB detectada pero no montada/no compatible (NTFS,
  checking, unsupported) desaparecía; y no había detección por
  UsbManager ni refresco al volver a primer plano.
  Corrección (cambio de enfoque, tres fuentes fusionadas siempre):
  StorageManager sin descartar volúmenes sin directory (ruta
  derivada /storage/<uuid>) ni sin montar + escaneo de /storage
  siempre (excluye emulated/self, interno nunca duplicado ni
  externo) + UsbManager.deviceList con receptor attach/detach y
  refrescos diferidos al montar. Fusión/clasificación puras en
  lib/domain/volumes.dart con tests (sin duplicados, uuid sin
  directory, /storage con interno presente, no montada visible,
  USB del puerto sin montar visible, SD montada no esconde USB).
  LOCAL: una tarjeta por unidad montada (nombre/espacio, abre o
  SAF) y tarjeta visible «detectada, Android no la montó» con
  diálogo (selector SAF, formato exFAT/FAT32, Archivos de
  Android) para no montada/USB del puerto; «sin unidad» solo si
  ni el puerto ni StorageManager ven nada. Refresco al reanudar,
  al tocar la tarjeta y en vivo por eventos. Raíces de
  selectores Mover/Copiar/Guardar y Red solo con montadas,
  actualizadas en vivo; concesión SAF persistente igual.
- Fallo 2 (mismo día): «al estar abriendo la instalación de un
  APK y luego volver hacerlo desde una tercera APK la pantalla
  se queda blanca». Causa: el manifiesto registra VIEW para
  application/vnd.android.package-archive desde v2.0.28 y
  «Instalar» lanzaba ACTION_VIEW genérico con NEW_TASK sin
  excluir la propia MauriExplorerAr; si quedaba predeterminada
  para APK, instalar se resolvía de vuelta a la propia app
  (bucle de apertura entrante) en vez de al instalador del
  sistema. Corrección: installApk nativo resuelve candidatos
  (con <queries> en el manifiesto para Android 11+), excluye
  siempre com.mauridev.mauriexplorer, prefiere instalador
  conocido del sistema/OEM o selector con
  EXTRA_EXCLUDE_COMPONENTS, ClipData + FLAG_GRANT_READ_URI_PERMISSION,
  misma tarea si hay actividad (volver del instalador cae en el
  visor), canRequestPackageInstalls con ida a ajustes de
  orígenes desconocidos y vuelta visible, y resultado legible
  en español si no hay instalador/permiso (lib/ui/apk_install.dart
  compartido por visor y menús Instalar de explorador/búsqueda;
  decisión pura en lib/domain/apk_install.dart con tests).
  Apertura entrante de APK desde tercera app: una sola vez por
  secuencia (IncomingSeqGate), consumo solo tras atender con el
  Navigator listo y frame programado, sin apilar el mismo visor,
  error visible con Volver si la copia entrante falla, ApkViewer
  externo con Guardar en…/Compartir/Instalar, carga apkInfo en
  segundo plano con timeout y Reintentar/Volver, redibujo al
  reanudar. Nunca blanco silencioso. Aclaración de Mauricio el
  mismo día: la pantalla blanca queda dentro de MauriExplorerAr,
  no en el instalador de Android. Por eso además la ventana
  Android deja de ser blanca (LaunchTheme/NormalTheme oscuros,
  launch_background #020B18 en vez de blanco, fondo oscuro bajo
  cualquier ruta en MaterialApp y ErrorWidget visible): si la
  actividad se recrea con el motor en caché o la superficie
  tarda en redibujar al volver/repetir, se ve el fondo oscuro
  normal o un error con salida, nunca blanco.
- Formato (pregunta de Mauricio: «¿para poder ser detectada la
  USB debe formatearse?»): no. El aviso de detectada no montada
  lo explica sin empujar a formatear: Android monta FAT32/exFAT
  en la mayoría de teléfonos, pero muchos no montan NTFS/ext4/
  APFS ni USB cifradas/dañadas; antes del formato, selector SAF,
  comprobar si Archivos de Android la ve y qué formato muestra
  el PC; formatear borra todo y solo es último recurso tras
  copia de seguridad, con exFAT recomendado para archivos
  grandes. Nunca se presenta formatear como requisito general
  para detectar la USB.
- Ciclo conectar → desconectar → conectar otra (síntoma exacto:
  al desconectar, el botón conservaba la capacidad de la USB
  anterior y al conectar otra no se actualizaba): receptores de
  medios/USB como broadcasts protegidos con RECEIVER_EXPORTED y
  más acciones (checking/bad_removal/nofs/unmountable),
  StorageVolumeCallback, refresco al reanudar y al tocar la
  tarjeta, foto periódica de seguridad en LOCAL cada 3 s, foto
  siempre nueva sin caché por ruta/uuid, raíces vivas en
  RootsChips/PathCrumbs y selectores (antes futuro congelado) y
  vuelta al interno si la carpeta abierta era de la USB
  retirada. Tests de transición montada A → ninguna → montada B
  con otra capacidad.
- LOCAL: «Vigilar descargas de WhatsApp» pasa abajo del todo,
  después de la cuadrícula (Almacenamiento, Descargas,
  Recientes, Favoritos, SD/USB y Papelera), pedido expreso de
  Mauricio; mantiene estado, contador de pendientes y acceso, y
  se llega por scroll/foco D-pad tras Papelera.
- Pull-to-refresh en LOCAL (pedido de Mauricio): arrastrar
  hacia abajo desde arriba refresca sin ir al botón actualizar
  (RefreshIndicator + AlwaysScrollableScrollPhysics, funciona
  aunque la lista quepa en pantalla). Recarga volúmenes SD/USB
  y capacidades (limpia la vieja al desconectar, lee la nueva
  al conectar otra), almacenamiento interno, Recibidos y
  estado/contador de la vigilancia de WhatsApp
  (WhatsAppWatch.refreshNow). Sin romper atrás/salir ni foco
  D-pad; en TV queda el botón de refrescar de la cabecera.
- Versión 2.0.30+2032 (versionCode 4032 en arm64). Misma firma
  estable de siempre: instala encima de v2.0.29 sin perder datos.

## v2.0.31 (2026-12-22): USB directa FAT32/exFAT/NTFS
- Síntoma en el teléfono de Mauricio con v2.0.30: la Kingston se
  detecta por el puerto C pero Android no la monta («android no
  pudo montarla») y el diálogo solo ofrecía Cerrar/Actualizar/
  selector SAF. Mauricio: «Mira quiero que soluciones ese error»
  y «Tengo memorias con esos 3 formatos y deseo que los detecte
  sea como sea» (FAT32, exFAT y NTFS obligatorios, abrir y
  escribir en los tres, sin formatear).
- Evaluación de librería: libaums 0.10.0 solo documenta SCSI +
  FAT32 (sin exFAT ni NTFS): no cubre el encargo. Motores
  propios en Java puro sin dependencias Android, probables
  localmente con javac e imágenes sintéticas:
  android/app/src/main/java/com/mauridev/mauriexplorer/usb/
  (BlockDevice, Le, UsbFs, Partitions MBR/GPT/superfloppy,
  FatFs FAT12/16/32, ExFatFs, NtfsFs con reconstrucción del
  índice $I30). Límites NTFS declarados: comprimidos/cifrados
  no se abren ni modifican; con lista de atributos solo copia
  fuera; error legible en español.
- Capa USB Host BOT/SCSI en Kotlin (UsbDirect.kt): permiso del
  sistema, interfaz mass storage, READ/WRITE(10) por trozos,
  progreso/cancelación, desconexión que limpia estado,
  diagnóstico para Koki. Manifest: usb.host required=false.
- Dart: domain/data/ui usb_direct (pantalla integrada, selector
  de partición, copiar en ambos sentidos, crear/renombrar/
  borrar, abrir vía caché), botón «Abrir USB directamente» en
  el diálogo de no montada (SAF secundario) y raíz «USB directa»
  como destino en Mover/Copiar/Guardar (storageRoots +
  copyEntity/moveEntity interceptan usb://). Si Android monta,
  sigue la ruta montada de v2.0.30.
- Pruebas locales con imágenes sintéticas en
  ~/workspace/mauriexplorer/tests-usb/ (fuera del repo): los
  tres formatos 64 MB (leer previo, copiar dentro 3.158.073 B
  idéntico, crear, renombrar, mover, sustituir, 200 archivos,
  borrar, persistencia) TODO OK; MBR/GPT dos particiones y
  archivo >4 GB en exFAT/NTFS de 8 GB. Tests Dart de firmas,
  MBR/GPT, compuerta de escritura y desconexión en
  test/usb_direct_test.dart.
- Versión 2.0.31+2033 (versionCode 4033 en arm64). Misma firma
  estable de siempre, release debuggable=false: instala encima
  de v2.0.30 sin perder datos.
