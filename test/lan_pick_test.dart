// Pruebas v2.0.24: selección de interfaz LAN para «Red local».
// Caso real de la captura de Mauricio (2026-12-14 08:36): con 5G
// activo la app anunciaba 10.41.202.177 (datos móviles CGNAT) en
// vez de la IP WiFi 192.168.x, y no descubría ningún dispositivo.
import 'package:flutter_test/flutter_test.dart';
import 'package:mauriexplorer/ui/network.dart';

void main() {
  group('rankLanCandidates', () {
    test('WiFi + datos móviles: gana la WiFi aunque datos enumere primero',
        () {
      final ranked = rankLanCandidates([
        ('rmnet0', '10.41.202.177'), // 5G de la captura
        ('wlan0', '192.168.1.48'),
      ]);
      expect(ranked.first.iface, 'wlan0');
      expect(ranked.first.ip, '192.168.1.48');
      expect(ranked.first.lanUsable, isTrue);
      final cell = ranked.firstWhere((c) => c.iface == 'rmnet0');
      expect(cell.lanUsable, isFalse);
    });

    test('solo datos móviles: ninguna candidata LAN utilizable', () {
      final ranked = rankLanCandidates([
        ('rmnet0', '10.41.202.177'),
        ('ccmni1', '10.88.3.9'),
      ]);
      expect(ranked.where((c) => c.lanUsable), isEmpty);
    });

    test('hotspot WiFi con 10.x: utilizable (es LAN real)', () {
      final ranked = rankLanCandidates([
        ('wlan0', '10.43.0.1'),
      ]);
      expect(ranked.first.lanUsable, isTrue);
    });

    test('hotspot 192.168.43.x gana a datos móviles', () {
      final ranked = rankLanCandidates([
        ('rmnet0', '10.41.202.177'),
        ('ap0', '192.168.43.1'),
      ]);
      expect(ranked.first.ip, '192.168.43.1');
      expect(ranked.first.lanUsable, isTrue);
    });

    test('Ethernet gana a VPN; VPN nunca es LAN', () {
      final ranked = rankLanCandidates([
        ('tun0', '10.8.0.2'),
        ('eth0', '192.168.1.20'),
      ]);
      expect(ranked.first.iface, 'eth0');
      expect(ranked.firstWhere((c) => c.iface == 'tun0').lanUsable, isFalse);
    });

    test('WiFi 172.16-31 utilizable; link-local 169.254 no', () {
      final ranked = rankLanCandidates([
        ('wlan0', '169.254.5.5'),
        ('wlan1', '172.20.10.3'),
      ]);
      expect(ranked.first.ip, '172.20.10.3');
      expect(ranked.first.lanUsable, isTrue);
      expect(
          ranked.firstWhere((c) => c.ip == '169.254.5.5').lanUsable, isFalse);
    });

    test('dos WiFi: 192.168 gana a 10.x desconocida', () {
      final ranked = rankLanCandidates([
        ('wlan1', '10.0.0.5'),
        ('wlan0', '192.168.0.10'),
      ]);
      expect(ranked.first.ip, '192.168.0.10');
    });

    test('IP inválida o loopback: nunca utilizable', () {
      final ranked = rankLanCandidates([
        ('wlan0', 'no-es-ip'),
        ('lo', '127.0.0.1'),
      ]);
      expect(ranked.where((c) => c.lanUsable), isEmpty);
    });
  });

  group('ifaceKindLabel', () {
    test('etiquetas legibles', () {
      expect(ifaceKindLabel('wlan0'), 'WiFi');
      expect(ifaceKindLabel('rmnet0'), 'Datos móviles');
      expect(ifaceKindLabel('tun0'), 'VPN');
      expect(ifaceKindLabel('eth0'), 'Ethernet');
    });
  });
}
