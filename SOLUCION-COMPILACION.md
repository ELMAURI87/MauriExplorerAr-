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
`flutter pub get`, `flutter build apk --debug --split-per-abi`, artefacto
`app` con `app-arm64-v8a-debug.apk`. Se dispara con push y manual; los push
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

## Firma estable
Desde v2.0.0 firma propia del proyecto: `android/app/mauriexplorer.jks`
(alias mauriexplorer) configurada en `android/app/build.gradle.kts` para
debug y release. La v1.0.0 salió con firma debug del runner, así que v2.0.0
exige desinstalar la v1 una sola vez; desde v2 todas se instalan encima
conservando datos. No cambiar el keystore.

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
