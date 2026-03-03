import 'dart:async';
import 'dart:convert';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'device_storage_service.dart';

class BLEService {
  static final BLEService _instance = BLEService._internal();
  factory BLEService() => _instance;
  BLEService._internal();

  StreamSubscription<List<ScanResult>>? _scanSubscription;
  List<BluetoothDevice> _discoveredDevices = [];
  final Map<String, int> _deviceRSSI = {};
  BluetoothDevice? _connectedDevice;
  List<BluetoothService> _services = [];
  bool _isAutoConnecting = false;

  // Getters
  List<BluetoothDevice> get discoveredDevices => _discoveredDevices;
  BluetoothDevice? get connectedDevice => _connectedDevice;
  List<BluetoothService> get services => _services;
  bool get isScanning => _scanSubscription != null;
  bool get isConnected => _connectedDevice != null;
  bool get isAutoConnecting => _isAutoConnecting;

  // Stream controllers for UI updates
  final StreamController<List<BluetoothDevice>> _devicesController =
      StreamController<List<BluetoothDevice>>.broadcast();
  final StreamController<BluetoothDevice?> _connectionController =
      StreamController<BluetoothDevice?>.broadcast();
  final StreamController<List<BluetoothService>> _servicesController =
      StreamController<List<BluetoothService>>.broadcast();

  Stream<List<BluetoothDevice>> get devicesStream => _devicesController.stream;
  Stream<BluetoothDevice?> get connectionStream => _connectionController.stream;
  Stream<List<BluetoothService>> get servicesStream => _servicesController.stream;

  // Initialize BLE
  Future<bool> initialize() async {
    try {
      final adapterState = await FlutterBluePlus.adapterState.first;
      if (adapterState != BluetoothAdapterState.on) {
        throw Exception('Bluetooth is not turned on');
      }
      return true;
    } catch (e) {
      print('BLE initialization error: $e');
      return false;
    }
  }

  // Start scanning for devices
  Future<void> startScan({Duration timeout = const Duration(seconds: 10)}) async {
    try {
      if (await FlutterBluePlus.isScanning.first) {
        await stopScan();
      }

      _discoveredDevices.clear();
      _devicesController.add(_discoveredDevices);

      _scanSubscription = FlutterBluePlus.scanResults.listen((results) {
        for (ScanResult result in results) {
          final deviceId = result.device.remoteId.str;
          _deviceRSSI[deviceId] = result.rssi;

          if (!_discoveredDevices.any((d) => d.remoteId == result.device.remoteId)) {
            _discoveredDevices.add(result.device);
            _devicesController.add(List.from(_discoveredDevices));
          }
        }
      });

      await FlutterBluePlus.startScan(timeout: timeout);
    } catch (e) {
      print('Scan error: $e');
    }
  }

  // Stop scanning
  Future<void> stopScan() async {
    try {
      await _scanSubscription?.cancel();
      _scanSubscription = null;
      await FlutterBluePlus.stopScan();
    } catch (e) {
      print('Stop scan error: $e');
    }
  }

  // Connect to a device
  Future<bool> connectToDevice(BluetoothDevice device) async {
    try {
      await device.connect(autoConnect: false, timeout: const Duration(seconds: 15));
      _connectedDevice = device;
      _connectionController.add(_connectedDevice);

      await DeviceStorageService.saveLastConnectedDevice(
        deviceId: device.remoteId.str,
        deviceName: getDeviceName(device),
      );
      await DeviceStorageService.setAutoConnectEnabled(true);

      await discoverServices(device);

      // Print all discovered services and characteristics for debugging
      print('✅ Connected to ${device.platformName}, services: ${_services.length}');
      for (var s in _services) {
        print('  SVC: ${s.serviceUuid}');
        for (var c in s.characteristics) {
          print('    CHAR: ${c.characteristicUuid}'
              ' read=${c.properties.read}'
              ' write=${c.properties.write}'
              ' writeNoResp=${c.properties.writeWithoutResponse}'
              ' notify=${c.properties.notify}');
        }
      }

      return true;
    } catch (e) {
      print('Connection error: $e');
      return false;
    }
  }

  // Disconnect from current device
  Future<void> disconnect() async {
    try {
      if (_connectedDevice != null) {
        await _connectedDevice!.disconnect();
        _connectedDevice = null;
        _connectionController.add(null);
        _services.clear();
        _servicesController.add(_services);
      }
    } catch (e) {
      print('Disconnection error: $e');
    }
  }

  // Discover services
  Future<void> discoverServices(BluetoothDevice device) async {
    try {
      _services = await device.discoverServices();
      _servicesController.add(_services);
    } catch (e) {
      print('Service discovery error: $e');
    }
  }

  // Read characteristic value
  Future<List<int>?> readCharacteristic(BluetoothCharacteristic characteristic) async {
    try {
      return await characteristic.read();
    } catch (e) {
      print('Read characteristic error: $e');
      return null;
    }
  }

  // Write to characteristic — prefers writeWithoutResponse (faster for ESP32)
  Future<bool> writeCharacteristic(BluetoothCharacteristic characteristic, List<int> value) async {
    try {
      if (characteristic.properties.writeWithoutResponse) {
        await characteristic.write(value, withoutResponse: true);
      } else {
        await characteristic.write(value, withoutResponse: false);
      }
      return true;
    } catch (e) {
      print('Write characteristic error: $e');
      return false;
    }
  }

  // Subscribe to characteristic notifications
  Stream<List<int>>? subscribeToCharacteristic(BluetoothCharacteristic characteristic) {
    try {
      return characteristic.lastValueStream;
    } catch (e) {
      print('Subscribe to characteristic error: $e');
      return null;
    }
  }

  // Get device connection state stream
  Stream<BluetoothConnectionState> getDeviceState(BluetoothDevice device) {
    return device.connectionState;
  }

  // Check if device is connected
  bool isDeviceConnected(BluetoothDevice device) {
    return _connectedDevice?.remoteId == device.remoteId;
  }

  // Get device name
  String getDeviceName(BluetoothDevice device) {
    return device.platformName.isNotEmpty ? device.platformName : 'Unknown Device';
  }

  // Get device ID
  String getDeviceId(BluetoothDevice device) {
    return device.remoteId.str;
  }

  // Get RSSI value (from scan result)
  int getRSSI(BluetoothDevice device) {
    return _deviceRSSI[device.remoteId.str] ?? 0;
  }

  // Convert bytes to string
  String bytesToString(List<int> bytes) {
    return utf8.decode(bytes);
  }

  // Convert string to bytes
  List<int> stringToBytes(String text) {
    return utf8.encode(text);
  }

  // Auto-connect to last connected device
  Future<bool> attemptAutoConnect() async {
    print('BLE Service: attemptAutoConnect called');

    if (_isAutoConnecting || _connectedDevice != null) {
      print('BLE Service: Already connecting or connected, returning false');
      return false;
    }

    final shouldAutoConnect = await DeviceStorageService.shouldAutoConnect();
    print('BLE Service: Should auto-connect: $shouldAutoConnect');
    if (!shouldAutoConnect) return false;

    final savedDeviceId = await DeviceStorageService.getSavedDeviceId();
    print('BLE Service: Saved device ID: $savedDeviceId');
    if (savedDeviceId == null) return false;

    _isAutoConnecting = true;
    print('BLE Service: Starting auto-connect process...');

    try {
      final completer = Completer<bool>();
      late StreamSubscription<List<BluetoothDevice>> subscription;
      BluetoothDevice? foundTargetDevice;

      subscription = devicesStream.listen((devices) {
        if (foundTargetDevice != null) return;
        for (final device in devices) {
          print('BLE Service: Checking device: ${device.remoteId.str} vs target: $savedDeviceId');
          if (device.remoteId.str == savedDeviceId) {
            print('BLE Service: Target device found!');
            foundTargetDevice = device;
            subscription.cancel();
            completer.complete(true);
            break;
          }
        }
      });

      await startScan(timeout: const Duration(seconds: 20));

      final deviceFound = await completer.future.timeout(
        const Duration(seconds: 20),
        onTimeout: () {
          print('BLE Service: Timeout waiting for device');
          subscription.cancel();
          return false;
        },
      );

      await stopScan();

      if (deviceFound && foundTargetDevice != null) {
        final connected = await connectToDevice(foundTargetDevice!);
        print('BLE Service: Connection result: $connected');
        _isAutoConnecting = false;
        return connected;
      }

      print('BLE Service: Device not found, auto-connect failed');
      _isAutoConnecting = false;
      return false;
    } catch (e) {
      print('BLE Service: Auto-connect error: $e');
      _isAutoConnecting = false;
      return false;
    }
  }

  Future<bool> isAutoConnectEnabled() async {
    return await DeviceStorageService.isAutoConnectEnabled();
  }

  Future<void> setAutoConnectEnabled(bool enabled) async {
    await DeviceStorageService.setAutoConnectEnabled(enabled);
  }

  Future<Map<String, dynamic>?> getSavedDeviceInfo() async {
    return await DeviceStorageService.getLastConnectedDevice();
  }

  Future<void> clearSavedDevice() async {
    await DeviceStorageService.clearLastConnectedDevice();
  }

  void dispose() {
    _scanSubscription?.cancel();
    _devicesController.close();
    _connectionController.close();
    _servicesController.close();
  }
}