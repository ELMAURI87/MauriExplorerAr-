# MauriExplorerAr
Explorador de archivos para móvil y Android TV. Creado por Mauricio Flores.
Flutter, Riverpod, data/domain/ui, minSdk 24, MANAGE_EXTERNAL_STORAGE + SAF, tema oscuro 3D azul, foco D-pad visible, banner/leanback TV, FileProvider, intent filters SEND/SEND_MULTIPLE/VIEW.

## Fases
1. ✅ Explorador + visores (imagen, vídeo, audio, PDF, texto/editor, APK info/instalar), inicio por categorías, breadcrumb, lista/cuadrícula, orden/filtros/ocultos, copiar/mover/renombrar/eliminar-papelera/crear/propiedades/favoritos/selección múltiple, recibir compartidos, compartir Android + hoja PasaArchivos (envío en fase 4).
2. ⏳ Descompresor/compresor ZIP/RAR/7z/TAR/GZ + búsqueda global con menú completo en pulsación larga.
3. ⏳ Navegador web interno con pestañas/descargas.
4. ⏳ Red/PasaArchivos (local QR/código + Cloudflare Worker señalización/relay), HTTP/FTP local, SMB/FTP/SFTP/WebDAV.
5. ⏳ Ajustes TV completos (PiP, subtítulos, gestos, etc.).

Compilar: `flutter pub get && flutter build apk --debug` o workflow de GitHub Actions incluido.

Proyecto separado de MauriMusic: repo, código y firma propios. Workflow propio en .github/workflows/build.yml (Flutter, APK arm64 debug).
