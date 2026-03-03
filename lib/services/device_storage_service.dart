import 'package:shared_preferences/shared_preferences.dart';

class DeviceStorageService {
  static const String _keyDeviceId   = 'last_device_id';
  static const String _keyDeviceName = 'last_device_name';
  static const String _keyAutoConnect = 'auto_connect_enabled';

  /// Save the last connected device's ID and name.
  static Future<void> saveLastConnectedDevice({
    required String deviceId,
    required String deviceName,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_keyDeviceId,   deviceId);
    await prefs.setString(_keyDeviceName, deviceName);
  }

  /// Returns the saved device ID, or null if none saved.
  static Future<String?> getSavedDeviceId() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(_keyDeviceId);
  }

  /// Returns a map with 'deviceId' and 'deviceName', or null if none saved.
  static Future<Map<String, dynamic>?> getLastConnectedDevice() async {
    final prefs = await SharedPreferences.getInstance();
    final id   = prefs.getString(_keyDeviceId);
    final name = prefs.getString(_keyDeviceName);
    if (id == null) return null;
    return {'deviceId': id, 'deviceName': name ?? ''};
  }

  /// Clears the saved device info.
  static Future<void> clearLastConnectedDevice() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_keyDeviceId);
    await prefs.remove(_keyDeviceName);
  }

  /// Enable or disable auto-connect.
  static Future<void> setAutoConnectEnabled(bool enabled) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_keyAutoConnect, enabled);
  }

  /// Returns true if auto-connect is enabled (defaults to false).
  static Future<bool> isAutoConnectEnabled() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool(_keyAutoConnect) ?? false;
  }

  /// Returns true if auto-connect is enabled AND a device ID is saved.
  static Future<bool> shouldAutoConnect() async {
    final enabled  = await isAutoConnectEnabled();
    final deviceId = await getSavedDeviceId();
    return enabled && deviceId != null;
  }
}