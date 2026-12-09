import 'package:flutter/services.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:whalepi_flutter/services/bluetooth_le_service.dart';

ScanResult _result({String name = '', List<Guid> services = const []}) =>
    ScanResult(
      device: BluetoothDevice.fromId('AA:BB:CC:DD:EE:FF'),
      advertisementData: AdvertisementData(
        advName: name,
        txPowerLevel: null,
        appearance: null,
        connectable: true,
        manufacturerData: const {},
        serviceData: const {},
        serviceUuids: services,
      ),
      rssi: -60,
      timeStamp: DateTime(2026),
    );

void main() {
  group('isWhalePi', () {
    test('matches the Nordic UART service even without a name', () {
      expect(
        BluetoothLeService.isWhalePi(
          _result(services: [BleUartUuids.nordicUart]),
        ),
        isTrue,
      );
    });

    test('matches the name case-insensitively', () {
      expect(BluetoothLeService.isWhalePi(_result(name: 'whalepi-03')), isTrue);
    });

    test('ignores other devices', () {
      expect(
        BluetoothLeService.isWhalePi(_result(name: 'Headphones')),
        isFalse,
      );
    });
  });

  group('describeScanError', () {
    test('explains Location being off', () {
      final msg = BluetoothLeService.describeScanError(
        PlatformException(
          code: 'startScan',
          message: 'Location services are required for Bluetooth scan',
        ),
      );
      expect(msg, contains('Turn on Location'));
    });

    test('explains a missing permission', () {
      final msg = BluetoothLeService.describeScanError(
        PlatformException(
          code: 'startScan',
          message:
              'Permission android.permission.BLUETOOTH_SCAN required to scan devices',
        ),
      );
      expect(msg, contains('permission'));
    });

    test('passes other errors through', () {
      expect(
        BluetoothLeService.describeScanError(Exception('boom')),
        contains('boom'),
      );
    });
  });
}
