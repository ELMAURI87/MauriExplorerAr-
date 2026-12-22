import 'package:flutter_test/flutter_test.dart';
import 'package:mauriexplorer/domain/apk_install.dart';
import 'package:mauriexplorer/domain/incoming_open.dart';
import 'package:mauriexplorer/domain/volumes.dart';

VolumeInfo _primary() => const VolumeInfo(
      path: '/storage/emulated/0',
      name: 'Interno',
      removable: false,
      primary: true,
      state: 'mounted',
      totalBytes: 128000,
      availableBytes: 64000,
    );

void main() {
  group('mergeVolumes (USB puerto C, regresión 2026-12-22)', () {
    test('USB en /storage aparece aunque el interno ya exista', () {
      // Antes el escaneo solo corría si la lista estaba vacía:
      // con el interno presente la USB nunca se añadía.
      final merged = mergeVolumes(
        fromStorageManager: [_primary()],
        fromStorageScan: const [
          VolumeInfo(
            path: '/storage/1234-ABCD',
            name: '1234-ABCD',
            removable: true,
            primary: false,
            state: 'mounted',
            totalBytes: 32000,
            availableBytes: 30000,
            source: 'storageScan',
          ),
        ],
      );
      final snap = StorageSnapshot(volumes: merged);
      expect(snap.externalVolumes, hasLength(1));
      expect(snap.externalVolumes.single.path, '/storage/1234-ABCD');
      expect(snap.externalVolumes.single.mounted, isTrue);
      expect(snap.mountedExternals, hasLength(1));
    });

    test('volumen sin directory gana ruta desde el uuid', () {
      final merged = mergeVolumes(
        fromStorageManager: [
          _primary(),
          const VolumeInfo(
            path: '',
            name: 'USB',
            removable: true,
            primary: false,
            state: 'mounted',
            uuid: '1234-ABCD',
          ),
        ],
        fromStorageScan: const [],
      );
      final usb = StorageSnapshot(volumes: merged).externalVolumes.single;
      expect(usb.path, '/storage/1234-ABCD');
      expect(usb.label, 'USB');
    });

    test('misma unidad por StorageManager y escaneo no se duplica', () {
      final merged = mergeVolumes(
        fromStorageManager: [
          _primary(),
          const VolumeInfo(
            path: '',
            name: 'Mi USB',
            removable: true,
            primary: false,
            state: 'mounted',
            uuid: '1234-ABCD',
          ),
        ],
        fromStorageScan: const [
          VolumeInfo(
            path: '/storage/1234-ABCD',
            name: '1234-ABCD',
            removable: true,
            primary: false,
            state: 'mounted',
            totalBytes: 32000,
            availableBytes: 30000,
            source: 'storageScan',
          ),
        ],
      );
      final externals = StorageSnapshot(volumes: merged).externalVolumes;
      expect(externals, hasLength(1));
      expect(externals.single.label, 'Mi USB');
      expect(externals.single.path, '/storage/1234-ABCD');
      expect(externals.single.totalBytes, 32000);
      expect(externals.single.source, 'merged');
    });

    test('volumen extraíble no montado sigue visible con estado', () {
      // NTFS en un teléfono que no lo monta: antes el filtro
      // !primary && mounted lo escondía y la UI decía que no
      // había ninguna unidad.
      final merged = mergeVolumes(
        fromStorageManager: [
          _primary(),
          const VolumeInfo(
            path: '',
            name: 'USB',
            removable: true,
            primary: false,
            state: 'unsupported',
            uuid: '9999-EEEE',
          ),
        ],
        fromStorageScan: const [],
      );
      final snap = StorageSnapshot(volumes: merged);
      expect(snap.externalVolumes, hasLength(1));
      expect(snap.externalVolumes.single.mounted, isFalse);
      expect(snap.externalVolumes.single.stateLabelEs,
          'Formato no compatible con Android');
      expect(snap.hasAnyExternal, isTrue);
    });

    test('el interno no se duplica ni se marca externo', () {
      final merged = mergeVolumes(
        fromStorageManager: [_primary()],
        fromStorageScan: const [
          VolumeInfo(
            path: '/storage/emulated',
            name: 'emulated',
            removable: true,
            primary: false,
            state: 'mounted',
            source: 'storageScan',
          ),
          VolumeInfo(
            path: '/storage/self',
            name: 'self',
            removable: true,
            primary: false,
            state: 'mounted',
            source: 'storageScan',
          ),
          VolumeInfo(
            path: '/storage/emulated/0',
            name: '0',
            removable: true,
            primary: false,
            state: 'mounted',
            source: 'storageScan',
          ),
        ],
      );
      expect(merged, hasLength(1));
      expect(merged.single.primary, isTrue);
      expect(merged.single.removable, isFalse);
      expect(StorageSnapshot(volumes: merged).externalVolumes, isEmpty);
    });
  });

  group('USB en el puerto sin montar (UsbManager)', () {
    test('dispositivo USB sin volumen se enseña como detectado', () {
      final snap = StorageSnapshot(
        volumes: [_primary()],
        usbDevices: const [
          UsbDeviceInfo(
            id: '/dev/bus/usb/001/002',
            name: 'SanDisk Ultra',
            isStorage: true,
          ),
        ],
      );
      expect(snap.unexplainedUsbDevices, hasLength(1));
      expect(snap.hasAnyExternal, isTrue);
    });

    test('USB ya montada no se duplica como no montada', () {
      final snap = StorageSnapshot(
        volumes: [
          _primary(),
          const VolumeInfo(
            path: '/storage/1234-ABCD',
            name: 'USB',
            removable: true,
            primary: false,
            state: 'mounted',
            uuid: '1234-ABCD',
          ),
        ],
        usbDevices: const [
          UsbDeviceInfo(id: 'usb1', name: 'SanDisk Ultra', isStorage: true),
        ],
      );
      expect(snap.unexplainedUsbDevices, isEmpty);
    });

    test('SD montada no esconde una USB del puerto sin montar', () {
      final snap = StorageSnapshot(
        volumes: [
          _primary(),
          const VolumeInfo(
            path: '/storage/AAAA-BBBB',
            name: 'Tarjeta SD',
            removable: true,
            primary: false,
            state: 'mounted',
            uuid: 'AAAA-BBBB',
          ),
        ],
        usbDevices: const [
          UsbDeviceInfo(id: 'usb1', name: 'SanDisk Ultra', isStorage: true),
        ],
      );
      expect(snap.unexplainedUsbDevices, hasLength(1));
    });

    test('dispositivo USB que no es almacenamiento no cuenta', () {
      final snap = StorageSnapshot(
        volumes: [_primary()],
        usbDevices: const [
          UsbDeviceInfo(id: 'usb1', name: 'Teclado', isStorage: false),
        ],
      );
      expect(snap.unexplainedUsbDevices, isEmpty);
      expect(snap.hasAnyExternal, isFalse);
    });
  });

  group('chooseInstaller (pantalla blanca al instalar APK)', () {
    test('excluye la propia MauriExplorerAr aunque sea predeterminada', () {
      final choice = chooseInstaller([
        ownPackage,
        'com.google.android.packageinstaller',
      ]);
      expect(choice.decision, InstallerDecision.direct);
      expect(choice.packageName, 'com.google.android.packageinstaller');
    });

    test('solo la propia app resuelve: sin instalador, sin bucle', () {
      final choice = chooseInstaller([ownPackage]);
      expect(choice.decision, InstallerDecision.noInstaller);
      expect(choice.packageName, isNull);
    });

    test('varios candidatos sin instalador claro: selector sin la propia',
        () {
      final choice = chooseInstaller([
        ownPackage,
        'com.example.uno',
        'com.example.dos',
      ]);
      expect(choice.decision, InstallerDecision.chooserExcludingOwn);
    });

    test('un único candidato ajeno se lanza directo', () {
      final choice = chooseInstaller([ownPackage, 'com.miui.packageinstaller']);
      expect(choice.decision, InstallerDecision.direct);
      expect(choice.packageName, 'com.miui.packageinstaller');
    });

    test('resultado nativo nulo es error legible, no blanco', () {
      final r = InstallResult.fromMap(null);
      expect(r.ok, isFalse);
      expect(r.message, contains('No se pudo iniciar la instalación'));
    });
  });

  group('apertura entrante de APK e idempotencia', () {
    test('APK desde tercera app clasifica y abre visor', () {
      const item = IncomingItem(
        path: '/cache/abiertos/app.apk',
        name: 'app.apk',
        mime: 'application/vnd.android.package-archive',
      );
      expect(item.kind, IncomingKind.apk);
      expect(routeIncoming(action: 'view', items: [item]),
          IncomingRoute.viewer);
    });

    test('cada secuencia se atiende una sola vez', () {
      final gate = IncomingSeqGate();
      expect(gate.accept(1), isTrue);
      expect(gate.accept(1), isFalse); // canal + reanudar a la vez
      expect(gate.accept(2), isTrue); // repetir con otro APK
      expect(gate.accept(1), isFalse); // secuencia vieja
      expect(gate.accept(3), isTrue);
    });
  });

  group('ciclo conectar → desconectar → conectar otra USB', () {
    VolumeInfo usb(String uuid, String name, int total, int free) =>
        VolumeInfo(
          path: '/storage/$uuid',
          name: name,
          removable: true,
          primary: false,
          state: 'mounted',
          totalBytes: total,
          availableBytes: free,
          uuid: uuid,
        );

    test('la capacidad vieja desaparece y la nueva la sustituye', () {
      final conA = StorageSnapshot(volumes: [
        _primary(),
        usb('1111-AAAA', 'USB A', 32000, 30000),
      ]);
      expect(conA.externalVolumes.single.label, 'USB A');
      expect(conA.externalVolumes.single.totalBytes, 32000);
      expect(mountedRoots(conA).map((r) => r.$1),
          contains('/storage/1111-AAAA'));

      // Desconectar: sin tarjeta externa ni raíz muerta.
      final sinNada = StorageSnapshot(volumes: [_primary()]);
      expect(sinNada.externalVolumes, isEmpty);
      expect(sinNada.hasAnyExternal, isFalse);
      expect(mountedRoots(sinNada).map((r) => r.$1),
          isNot(contains('/storage/1111-AAAA')));

      // Conectar otra: nombre y capacidad nuevos, sin reutilizar A.
      final conB = StorageSnapshot(volumes: [
        _primary(),
        usb('2222-BBBB', 'USB B', 128000, 100000),
      ]);
      expect(conB.externalVolumes.single.label, 'USB B');
      expect(conB.externalVolumes.single.totalBytes, 128000);
      expect(conB.externalVolumes.single.availableBytes, 100000);
      expect(mountedRoots(conB).map((r) => r.$1),
          contains('/storage/2222-BBBB'));
      expect(mountedRoots(conB).map((r) => r.$1),
          isNot(contains('/storage/1111-AAAA')));
    });
  });
}
