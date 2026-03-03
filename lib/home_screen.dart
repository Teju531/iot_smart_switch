import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:permission_handler/permission_handler.dart';
import '../services/ble_service.dart';

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  // ── Exact UUIDs from your ESP32 firmware ──────────────────────────────────
  static const String _targetServiceUuid = '33ff';
  static const String _targetCharUuid    = '11ff';

  final BLEService _bleService = BLEService();

  // Each entry: { device, characteristic, plugStates[4], isWriting, readTimer }
  final List<Map<String, dynamic>> _connectedModules = [];
  String _btStatus = '';

  // ── Permissions & scanner ─────────────────────────────────────────────────

  Future<void> _openBluetoothScanner() async {
    final statuses = await [
      Permission.bluetoothScan,
      Permission.bluetoothConnect,
      Permission.locationWhenInUse,
    ].request();

    if (statuses.values.any((s) => s.isDenied || s.isPermanentlyDenied)) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Bluetooth permissions are required.')),
      );
      return;
    }

    if (await FlutterBluePlus.adapterState.first != BluetoothAdapterState.on) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Please enable Bluetooth.')),
      );
      return;
    }

    if (!mounted) return;
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (_) => _BluetoothScanSheet(
        alreadyConnected: _connectedModules
            .map((m) => (m['device'] as BluetoothDevice).remoteId.str)
            .toList(),
        onDeviceSelected: _connectToDevice,
      ),
    );
  }

  // ── Connect using BLEService ──────────────────────────────────────────────

  Future<void> _connectToDevice(BluetoothDevice device) async {
    Navigator.pop(context);
    setState(() => _btStatus = 'Connecting to ${device.platformName}…');

    try {
      // Use BLEService to connect + discover services
      final success = await _bleService.connectToDevice(device);
      if (!success) throw Exception('connectToDevice returned false');

      // BLEService.connectToDevice already calls discoverServices internally
      final services = _bleService.services;
      // TEMP DEBUG - shows real UUIDs from ESP32
      if (mounted) {
        final info = StringBuffer();
        for (var s in services) {
          info.writeln('SERVICE:\n${s.serviceUuid}\n');
          for (var c in s.characteristics) {
            info.writeln('  CHAR: ${c.characteristicUuid}');
            info.writeln('  read=${c.properties.read} write=${c.properties.write}');
            info.writeln('  writeNoResp=${c.properties.writeWithoutResponse}\n');
          }
        }
        showDialog(
          context: context,
          builder: (_) => AlertDialog(
            title: const Text('ESP32 UUIDs'),
            content: SingleChildScrollView(child: Text(info.toString())),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('OK'),
              ),
            ],
          ),
        );
      }

      print('Services discovered: ${services.length}');
      for (var s in services) {
        print('SVC: ${s.serviceUuid}');
        for (var c in s.characteristics) {
          print('  CHAR: ${c.characteristicUuid}'
              ' | read=${c.properties.read}'
              ' | write=${c.properties.write}'
              ' | writeNoResp=${c.properties.writeWithoutResponse}'
              ' | notify=${c.properties.notify}');
        }
      }

      // Find the target characteristic
      BluetoothCharacteristic? found;
      for (var s in services) {
        if (s.serviceUuid.toString().toLowerCase() == _targetServiceUuid) {
          for (var c in s.characteristics) {
            if (c.characteristicUuid.toString().toLowerCase() == _targetCharUuid) {
              found = c;
              print('✅ Found target char: ${c.characteristicUuid}');
              break;
            }
          }
        }
        if (found != null) break;
      }

      if (found == null) {
        print('⚠️  Target UUID not matched — falling back to first writable char');
        for (var s in services) {
          for (var c in s.characteristics) {
            if (c.properties.write || c.properties.writeWithoutResponse) {
              found = c;
              print('✅ Fallback char: ${c.characteristicUuid}');
              break;
            }
          }
          if (found != null) break;
        }
      }

      final module = {
        'device':         device,
        'characteristic': found,
        'plugStates':     [false, false, false, false],
        'isWriting':      false,
        'readTimer':      null as Timer?,
      };

      setState(() {
        _connectedModules.add(module);
        _btStatus = '';
      });

      // Watch for disconnection
      device.connectionState.listen((state) {
        if (state == BluetoothConnectionState.disconnected && mounted) {
          _removeModule(device.remoteId.str);
        }
      });

      if (found != null) {
        await _readState(module);
        _startPeriodicReading(module);
      }

      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(found != null
            ? 'Connected to ${device.platformName}'
            : 'Connected but characteristic not found — check UUIDs'),
        backgroundColor: found != null ? const Color(0xFF5ACB5A) : Colors.orange,
        duration: const Duration(seconds: 3),
      ));
    } catch (e) {
      print('❌ Connection error: $e');
      setState(() => _btStatus = '');
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Connection failed: $e'), backgroundColor: Colors.red),
      );
    }
  }

  void _removeModule(String remoteId) {
    final idx = _connectedModules.indexWhere(
        (m) => (m['device'] as BluetoothDevice).remoteId.str == remoteId);
    if (idx >= 0) {
      (_connectedModules[idx]['readTimer'] as Timer?)?.cancel();
      if (mounted) setState(() => _connectedModules.removeAt(idx));
    }
  }

  // ── Read state from ESP32 ─────────────────────────────────────────────────
  // ESP32 sends back: *XXXX  e.g. *1010

  Future<void> _readState(Map<String, dynamic> module) async {
    final char = module['characteristic'] as BluetoothCharacteristic?;
    if (char == null || (module['isWriting'] as bool)) return;
    try {
      // Use BLEService.readCharacteristic
      final value = await _bleService.readCharacteristic(char);
      if (value != null && value.isNotEmpty && mounted) {
        _parseState(module, value);
      }
    } catch (e) {
      print('Read error: $e');
    }
  }

  void _parseState(Map<String, dynamic> module, List<int> data) {
    final str      = String.fromCharCodes(data);
    print('ESP32 → "$str"');
    // Format *XXXX — skip first char
    final stateStr = str.length > 1 ? str.substring(1) : str;
    if (stateStr.length >= 4 && mounted) {
      setState(() {
        final states = module['plugStates'] as List<bool>;
        for (int i = 0; i < 4; i++) {
          states[i] = stateStr[i] == '1';
        }
      });
      print('States: ${(module['plugStates'] as List<bool>)}');
    }
  }

  void _startPeriodicReading(Map<String, dynamic> module) {
    (module['readTimer'] as Timer?)?.cancel();
    module['readTimer'] = Timer.periodic(const Duration(milliseconds: 2500), (_) {
      if (!(module['isWriting'] as bool) && mounted) {
        _readState(module);
      }
    });
  }

  void _stopReading(Map<String, dynamic> module) {
    (module['readTimer'] as Timer?)?.cancel();
    module['readTimer'] = null;
  }

  // ── Write state to ESP32 ──────────────────────────────────────────────────
  // Format: "1010"  (4 binary digits, no *)
  // Uses BLEService.writeCharacteristic which matches DeviceDetailScreen exactly

  Future<void> _writeState(Map<String, dynamic> module) async {
    final char = module['characteristic'] as BluetoothCharacteristic?;
    if (char == null || (module['isWriting'] as bool)) return;

    setState(() => module['isWriting'] = true);
    try {
      final stateStr = (module['plugStates'] as List<bool>)
          .map((s) => s ? '1' : '0')
          .join();
      // Convert string to bytes the same way DeviceDetailScreen does:
      // stateStr.codeUnits  e.g. "1010" → [49, 48, 49, 48]
      final data = stateStr.codeUnits;
      print('Phone → ESP32: "$stateStr"  bytes: $data');

      // Use BLEService.writeCharacteristic (same as DeviceDetailScreen)
      final ok = await _bleService.writeCharacteristic(char, data);
      print(ok ? '✅ Write OK' : '❌ Write returned false');
    } catch (e) {
      print('❌ Write error: $e');
    } finally {
      if (mounted) setState(() => module['isWriting'] = false);
    }
  }

  // ── Toggle individual plug ────────────────────────────────────────────────

  Future<void> _togglePlug(Map<String, dynamic> module, int i) async {
    _stopReading(module);
    await _readState(module);
    setState(() {
      final states = module['plugStates'] as List<bool>;
      states[i] = !states[i];
    });
    await _writeState(module);
    _startPeriodicReading(module);
  }

  Future<void> _setAll(Map<String, dynamic> module, bool on) async {
    _stopReading(module);
    await _readState(module);
    setState(() {
      final states = module['plugStates'] as List<bool>;
      for (int i = 0; i < 4; i++) states[i] = on;
    });
    await _writeState(module);
    _startPeriodicReading(module);
  }

  Future<void> _disconnectModule(Map<String, dynamic> module) async {
    _stopReading(module);
    await _bleService.disconnect();
    _removeModule((module['device'] as BluetoothDevice).remoteId.str);
  }

  void _openControlPanel(Map<String, dynamic> module) {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (_) => StatefulBuilder(
        builder: (ctx, setSheet) => _ControlPanel(
          module: module,
          onTogglePlug: (i) async { await _togglePlug(module, i); setSheet(() {}); },
          onAllOn:  () async { await _setAll(module, true);  setSheet(() {}); },
          onAllOff: () async { await _setAll(module, false); setSheet(() {}); },
          onDisconnect: () { Navigator.pop(ctx); _disconnectModule(module); },
        ),
      ),
    );
  }

  @override
  void dispose() {
    for (var m in _connectedModules) {
      (m['readTimer'] as Timer?)?.cancel();
    }
    super.dispose();
  }

  // ── Build ─────────────────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(0xFFF2F2F2),
      body: SafeArea(
        child: Stack(
          children: [
            SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(20, 14, 20, 120),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const SizedBox(height: 8),

                  // Top bar
                  Row(children: const [
                    Spacer(),
                    Text("Home", style: TextStyle(
                        color: Color(0xFF4B4FA3), fontWeight: FontWeight.w700, fontSize: 22)),
                    Spacer(),
                    Icon(Icons.notifications_none, color: Color(0xFF4B4FA3), size: 24),
                  ]),

                  // Connecting banner
                  if (_btStatus.isNotEmpty) ...[
                    const SizedBox(height: 8),
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                      decoration: BoxDecoration(
                        color: const Color(0xFFF08A2A).withOpacity(0.15),
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(color: const Color(0xFFF08A2A)),
                      ),
                      child: Row(children: [
                        const SizedBox(width: 16, height: 16,
                            child: CircularProgressIndicator(strokeWidth: 2, color: Color(0xFFF08A2A))),
                        const SizedBox(width: 10),
                        Text(_btStatus, style: const TextStyle(
                            color: Color(0xFFF08A2A), fontSize: 12, fontWeight: FontWeight.w600)),
                      ]),
                    ),
                  ],

                  const SizedBox(height: 24),

                  // Header card
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
                    decoration: BoxDecoration(
                      color: const Color(0xFF4B4FA3),
                      borderRadius: BorderRadius.circular(18),
                      boxShadow: const [BoxShadow(
                          color: Color(0x26000000), blurRadius: 8, offset: Offset(0, 4))],
                    ),
                    child: const Row(children: [
                      CircleAvatar(radius: 24, backgroundColor: Colors.white24,
                          child: Icon(Icons.person, color: Colors.white, size: 26)),
                      SizedBox(width: 12),
                      Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        Text("Good Morning!", style: TextStyle(
                            color: Colors.white, fontSize: 16, fontWeight: FontWeight.w700)),
                        SizedBox(height: 4),
                        Text("Vivek V", style: TextStyle(color: Colors.white, fontSize: 14)),
                      ])),
                      Column(crossAxisAlignment: CrossAxisAlignment.end, children: [
                        Text("May 30", style: TextStyle(
                            color: Colors.white, fontSize: 15, fontWeight: FontWeight.w700)),
                        SizedBox(height: 6),
                        Text("10:30 PM", style: TextStyle(color: Colors.white, fontSize: 14)),
                      ]),
                    ]),
                  ),

                  const SizedBox(height: 30),

                  // My Channels
                  Row(children: [
                    const Icon(Icons.square_rounded, color: Color(0xFF0A0F66), size: 18),
                    const SizedBox(width: 8),
                    const Text("My Channels", style: TextStyle(
                        color: Color(0xFF0A0F66), fontSize: 18, fontWeight: FontWeight.w700)),
                    const Spacer(),
                    OutlinedButton.icon(
                      onPressed: () => Navigator.pushNamed(context, '/my-channels'),
                      style: OutlinedButton.styleFrom(
                        side: const BorderSide(color: Color(0xFF6C74F3), width: 2),
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
                        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                      ),
                      iconAlignment: IconAlignment.end,
                      icon: const Icon(Icons.arrow_forward, color: Color(0xFF6C74F3)),
                      label: const Text("View All Channels",
                          style: TextStyle(color: Color(0xFF6C74F3), fontSize: 12)),
                    ),
                  ]),
                  const SizedBox(height: 8),
                  const Text("List of existing channels", style: TextStyle(
                      color: Color(0xFF888888), fontSize: 16, fontStyle: FontStyle.italic)),
                  const SizedBox(height: 16),

                  InkWell(
                    borderRadius: BorderRadius.circular(18),
                    onTap: () => Navigator.pushNamed(context, '/channel-home'),
                    child: Container(
                      width: 156, height: 116, padding: const EdgeInsets.all(18),
                      decoration: BoxDecoration(
                        color: const Color(0xFFCFD0E6), borderRadius: BorderRadius.circular(18),
                        boxShadow: const [BoxShadow(
                            color: Color(0x1A000000), blurRadius: 8, offset: Offset(0, 4))],
                      ),
                      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        const Icon(Icons.square_rounded, color: Color(0xFF4B4FA3), size: 18),
                        const Spacer(),
                        const Text("Migro_CH1", style: TextStyle(
                            color: Color(0xFF4B4FA3), fontSize: 16, fontWeight: FontWeight.w700)),
                        const SizedBox(height: 5),
                        Text("${_connectedModules.length} Connected",
                            style: const TextStyle(color: Color(0xFFF08A2A), fontSize: 13)),
                      ]),
                    ),
                  ),

                  const SizedBox(height: 32),

                  // Connected Devices header
                  Row(children: [
                    const Icon(Icons.power, color: Color(0xFF0A0F66), size: 18),
                    const SizedBox(width: 8),
                    const Text("Connected Devices", style: TextStyle(
                        color: Color(0xFF0A0F66), fontSize: 18, fontWeight: FontWeight.w700)),
                    const Spacer(),
                    GestureDetector(
                      onTap: _openBluetoothScanner,
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                        decoration: BoxDecoration(
                          color: const Color(0xFF4B4FA3),
                          borderRadius: BorderRadius.circular(18),
                        ),
                        child: const Row(children: [
                          Icon(Icons.add, color: Colors.white, size: 16),
                          SizedBox(width: 4),
                          Text("Add Device", style: TextStyle(
                              color: Colors.white, fontSize: 12, fontWeight: FontWeight.w600)),
                        ]),
                      ),
                    ),
                  ]),
                  const SizedBox(height: 18),

                  // Empty state
                  if (_connectedModules.isEmpty)
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.symmetric(vertical: 40),
                      decoration: BoxDecoration(
                        color: Colors.white,
                        borderRadius: BorderRadius.circular(18),
                        border: Border.all(color: const Color(0xFFCFD0E6), width: 1.5),
                      ),
                      child: Column(children: [
                        Icon(Icons.bluetooth_disabled, color: Colors.grey[300], size: 48),
                        const SizedBox(height: 12),
                        Text("No devices connected",
                            style: TextStyle(color: Colors.grey[500],
                                fontSize: 15, fontWeight: FontWeight.w600)),
                        const SizedBox(height: 4),
                        Text('Tap "Add Device" to connect via Bluetooth',
                            style: TextStyle(color: Colors.grey[400], fontSize: 12)),
                      ]),
                    )
                  else
                    GridView.count(
                      crossAxisCount: 2, shrinkWrap: true,
                      physics: const NeverScrollableScrollPhysics(),
                      mainAxisSpacing: 12, crossAxisSpacing: 12,
                      childAspectRatio: 156 / 140,
                      children: _connectedModules
                          .map((m) => _buildModuleCard(m))
                          .toList(),
                    ),

                  const SizedBox(height: 20),
                ],
              ),
            ),

            // Bottom dock
            Positioned(
              left: 0, right: 0, bottom: 12,
              child: SafeArea(
                top: false,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.end,
                      children: [
                        _buildDockCircle(context, Icons.person,
                            onTap: () => Navigator.pushNamed(context, '/profile')),
                        const SizedBox(width: 10),
                        _buildDockCircle(context, Icons.nightlight_round,
                            onTap: () => Navigator.pushNamed(context, '/mode-settings')),
                        const SizedBox(width: 10),
                        _buildDockCircle(context, Icons.square_rounded,
                            onTap: () => Navigator.pushNamed(context, '/my-channels')),
                        const SizedBox(width: 10),
                        _buildDockCircle(context, Icons.power,
                            onTap: () => Navigator.pushNamed(context, '/channel-home')),
                        const SizedBox(width: 10),
                        GestureDetector(
                          onTap: _openBluetoothScanner,
                          child: Container(
                            width: 28, height: 28,
                            decoration: BoxDecoration(
                              color: _connectedModules.isNotEmpty
                                  ? const Color(0xFF5ACB5A)
                                  : const Color(0xFF0C0C54),
                              shape: BoxShape.circle,
                            ),
                            child: const Icon(Icons.meeting_room, color: Colors.white, size: 14),
                          ),
                        ),
                        const SizedBox(width: 12),
                        GestureDetector(
                          onTap: () => Navigator.pushNamedAndRemoveUntil(
                              context, '/login', (r) => false),
                          child: Container(
                            width: 40, height: 40,
                            decoration: const BoxDecoration(
                                color: Color(0xFFFF4A4A), shape: BoxShape.circle),
                            child: const Icon(Icons.close, color: Colors.white, size: 24),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildModuleCard(Map<String, dynamic> module) {
    final device     = module['device'] as BluetoothDevice;
    final plugStates = module['plugStates'] as List<bool>;
    final onCount    = plugStates.where((s) => s).length;
    final isWriting  = module['isWriting'] as bool;
    final name       = device.platformName.isNotEmpty
        ? device.platformName : 'ESP32 Module';

    return GestureDetector(
      onTap: () => _openControlPanel(module),
      child: Container(
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: const Color(0xFFF7F7F7),
          borderRadius: BorderRadius.circular(18),
          boxShadow: const [BoxShadow(
              color: Color(0x1A000000), blurRadius: 6, offset: Offset(0, 2))],
        ),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            Container(
              width: 36, height: 36,
              decoration: BoxDecoration(
                color: const Color(0xFF4B4FA3).withOpacity(0.1),
                borderRadius: BorderRadius.circular(10),
              ),
              child: const Icon(Icons.developer_board, color: Color(0xFF4B4FA3), size: 20),
            ),
            const Spacer(),
            if (isWriting)
              const SizedBox(width: 14, height: 14,
                  child: CircularProgressIndicator(strokeWidth: 2, color: Color(0xFF4B4FA3)))
            else
              Container(width: 8, height: 8,
                  decoration: const BoxDecoration(
                      color: Color(0xFF5ACB5A), shape: BoxShape.circle)),
          ]),
          const SizedBox(height: 10),
          Text(name, style: const TextStyle(
              color: Color(0xFF4B4FA3), fontSize: 13, fontWeight: FontWeight.w700),
              maxLines: 1, overflow: TextOverflow.ellipsis),
          const SizedBox(height: 4),
          Text('$onCount/4 plugs ON',
              style: const TextStyle(color: Color(0xFFF08A2A), fontSize: 11)),
          const SizedBox(height: 8),
          Row(children: List.generate(4, (i) {
            final on = plugStates[i];
            return Expanded(
              child: Container(
                margin: EdgeInsets.only(right: i < 3 ? 4 : 0),
                height: 4,
                decoration: BoxDecoration(
                  color: on ? const Color(0xFF5ACB5A) : const Color(0xFFE0E0E0),
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            );
          })),
          const SizedBox(height: 6),
          const Row(children: [
            Spacer(),
            Text("Tap to control",
                style: TextStyle(color: Color(0xFF6C74F3), fontSize: 10, fontWeight: FontWeight.w600)),
            Icon(Icons.arrow_forward_ios, color: Color(0xFF6C74F3), size: 10),
          ]),
        ]),
      ),
    );
  }

  Widget _buildDockCircle(BuildContext context, IconData icon, {VoidCallback? onTap}) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        width: 28, height: 28,
        decoration: const BoxDecoration(color: Color(0xFF0C0C54), shape: BoxShape.circle),
        child: Icon(icon, color: Colors.white, size: 14),
      ),
    );
  }
}

// ══════════════════════════════════════════════════════════════════════════════
// Bluetooth Scan Sheet
// ══════════════════════════════════════════════════════════════════════════════

class _BluetoothScanSheet extends StatefulWidget {
  final List<String> alreadyConnected;
  final Function(BluetoothDevice) onDeviceSelected;
  const _BluetoothScanSheet(
      {required this.alreadyConnected, required this.onDeviceSelected});

  @override
  State<_BluetoothScanSheet> createState() => _BluetoothScanSheetState();
}

class _BluetoothScanSheetState extends State<_BluetoothScanSheet> {
  final BLEService _bleService = BLEService();
  final List<ScanResult> _results = [];
  StreamSubscription<List<ScanResult>>? _scanSub;
  bool _isScanning = false;

  @override
  void initState() { super.initState(); _startScan(); }

  void _startScan() {
    setState(() { _isScanning = true; _results.clear(); });
    FlutterBluePlus.startScan(timeout: const Duration(seconds: 10));
    _scanSub = FlutterBluePlus.scanResults.listen((r) {
      if (mounted) setState(() { _results..clear()..addAll(r); });
    });
    FlutterBluePlus.isScanning.listen((s) {
      if (!s && mounted) setState(() => _isScanning = false);
    });
  }

  @override
  void dispose() {
    _scanSub?.cancel();
    FlutterBluePlus.stopScan();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final visible = _results.where((r) => r.device.platformName.isNotEmpty).toList();

    return Container(
      height: MediaQuery.of(context).size.height * 0.65,
      decoration: const BoxDecoration(
        color: Color(0xFFF2F2F2),
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      child: Column(children: [
        const SizedBox(height: 12),
        Container(width: 40, height: 4,
            decoration: BoxDecoration(color: const Color(0xFFCCCCCC),
                borderRadius: BorderRadius.circular(2))),
        const SizedBox(height: 16),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 20),
          child: Row(children: [
            const Icon(Icons.bluetooth, color: Color(0xFF4B4FA3)),
            const SizedBox(width: 8),
            const Text("Add Bluetooth Device", style: TextStyle(
                color: Color(0xFF0A0F66), fontSize: 18, fontWeight: FontWeight.w700)),
            const Spacer(),
            if (_isScanning)
              const SizedBox(width: 20, height: 20,
                  child: CircularProgressIndicator(strokeWidth: 2, color: Color(0xFF4B4FA3)))
            else
              GestureDetector(onTap: _startScan,
                  child: const Icon(Icons.refresh, color: Color(0xFF4B4FA3))),
          ]),
        ),
        const SizedBox(height: 16),
        Expanded(
          child: visible.isEmpty
              ? Center(child: Column(mainAxisSize: MainAxisSize.min, children: [
                  const Icon(Icons.bluetooth_searching, color: Color(0xFFCFD0E6), size: 48),
                  const SizedBox(height: 12),
                  Text(_isScanning ? "Scanning for devices…" : "No devices found. Tap ↻ to retry.",
                      style: const TextStyle(color: Color(0xFF888888), fontSize: 14)),
                ]))
              : ListView.builder(
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  itemCount: visible.length,
                  itemBuilder: (_, i) {
                    final r = visible[i];
                    final alreadyConn =
                        widget.alreadyConnected.contains(r.device.remoteId.str);
                    return _DeviceTile(
                      name: r.device.platformName,
                      address: r.device.remoteId.str,
                      rssi: r.rssi,
                      alreadyConnected: alreadyConn,
                      onTap: alreadyConn ? null : () => widget.onDeviceSelected(r.device),
                    );
                  }),
        ),
      ]),
    );
  }
}

class _DeviceTile extends StatelessWidget {
  final String name, address;
  final int rssi;
  final bool alreadyConnected;
  final VoidCallback? onTap;

  const _DeviceTile({
    required this.name, required this.address,
    required this.rssi,  required this.alreadyConnected,
    required this.onTap,
  });

  IconData _signal() {
    if (rssi >= -60) return Icons.signal_wifi_4_bar;
    if (rssi >= -75) return Icons.network_wifi_3_bar;
    return Icons.network_wifi_1_bar;
  }

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        margin: const EdgeInsets.only(bottom: 10),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        decoration: BoxDecoration(
          color: alreadyConnected ? const Color(0xFFEEFFEE) : Colors.white,
          borderRadius: BorderRadius.circular(14),
          border: alreadyConnected
              ? Border.all(color: const Color(0xFF5ACB5A), width: 1.5)
              : null,
          boxShadow: const [BoxShadow(
              color: Color(0x1A000000), blurRadius: 6, offset: Offset(0, 2))],
        ),
        child: Row(children: [
          Icon(Icons.bluetooth,
              color: alreadyConnected ? const Color(0xFF5ACB5A) : const Color(0xFF4B4FA3),
              size: 20),
          const SizedBox(width: 12),
          Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(name, style: TextStyle(
                color: alreadyConnected ? const Color(0xFF5ACB5A) : const Color(0xFF0A0F66),
                fontWeight: FontWeight.w600, fontSize: 14)),
            Text(address, style: const TextStyle(color: Color(0xFF888888), fontSize: 11)),
          ])),
          if (alreadyConnected)
            const Text("Connected",
                style: TextStyle(color: Color(0xFF5ACB5A), fontSize: 11, fontWeight: FontWeight.w600))
          else ...[
            Icon(_signal(), color: const Color(0xFF6C74F3), size: 18),
            const SizedBox(width: 4),
            Text('$rssi dBm', style: const TextStyle(color: Color(0xFF888888), fontSize: 10)),
            const SizedBox(width: 8),
            const Icon(Icons.chevron_right, color: Color(0xFF6C74F3), size: 20),
          ],
        ]),
      ),
    );
  }
}

// ══════════════════════════════════════════════════════════════════════════════
// Control Panel
// ══════════════════════════════════════════════════════════════════════════════

class _ControlPanel extends StatelessWidget {
  final Map<String, dynamic> module;
  final Function(int) onTogglePlug;
  final VoidCallback onAllOn;
  final VoidCallback onAllOff;
  final VoidCallback onDisconnect;

  const _ControlPanel({
    required this.module, required this.onTogglePlug,
    required this.onAllOn, required this.onAllOff, required this.onDisconnect,
  });

  static const _plugLabels = ['Plug 1', 'Plug 2', 'Plug 3', 'Plug 4'];
  static const _plugIcons  = [
    Icons.lightbulb_outline, Icons.toys,
    Icons.desktop_windows,   Icons.tv,
  ];

  @override
  Widget build(BuildContext context) {
    final device     = module['device'] as BluetoothDevice;
    final plugStates = module['plugStates'] as List<bool>;
    final isWriting  = module['isWriting'] as bool;
    final name       = device.platformName.isNotEmpty
        ? device.platformName : 'ESP32 Module';

    return Container(
      height: MediaQuery.of(context).size.height * 0.75,
      decoration: const BoxDecoration(
        color: Color(0xFFF2F2F2),
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      child: Column(children: [
        const SizedBox(height: 12),
        Container(width: 40, height: 4,
            decoration: BoxDecoration(color: const Color(0xFFCCCCCC),
                borderRadius: BorderRadius.circular(2))),
        const SizedBox(height: 16),

        // Header
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 20),
          child: Row(children: [
            const Icon(Icons.bluetooth_connected, color: Color(0xFF5ACB5A), size: 20),
            const SizedBox(width: 8),
            Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(name, style: const TextStyle(
                  color: Color(0xFF0A0F66), fontSize: 18, fontWeight: FontWeight.w700),
                  overflow: TextOverflow.ellipsis),
              Text(device.remoteId.str,
                  style: const TextStyle(color: Color(0xFF888888), fontSize: 11)),
            ])),
            if (isWriting)
              const Padding(
                padding: EdgeInsets.only(right: 10),
                child: SizedBox(width: 16, height: 16,
                    child: CircularProgressIndicator(strokeWidth: 2, color: Color(0xFF4B4FA3))),
              ),
            GestureDetector(
              onTap: onDisconnect,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                decoration: BoxDecoration(
                  color: const Color(0xFFFF4A4A).withOpacity(0.1),
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: const Color(0xFFFF4A4A)),
                ),
                child: const Text("Disconnect",
                    style: TextStyle(color: Color(0xFFFF4A4A),
                        fontSize: 12, fontWeight: FontWeight.w600)),
              ),
            ),
          ]),
        ),

        const SizedBox(height: 24),

        // Plug grid
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 20),
          child: GridView.count(
            crossAxisCount: 2, shrinkWrap: true,
            physics: const NeverScrollableScrollPhysics(),
            mainAxisSpacing: 12, crossAxisSpacing: 12,
            childAspectRatio: 156 / 100,
            children: List.generate(4, (i) {
              final isOn  = plugStates[i];
              final color = isOn ? const Color(0xFF5ACB5A) : const Color(0xFFE86B6B);
              return GestureDetector(
                onTap: () => onTogglePlug(i),
                child: AnimatedContainer(
                  duration: const Duration(milliseconds: 200),
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: isOn
                        ? const Color(0xFF5ACB5A).withOpacity(0.1)
                        : const Color(0xFFF7F7F7),
                    borderRadius: BorderRadius.circular(16),
                    border: Border.all(color: color, width: 1.5),
                    boxShadow: const [BoxShadow(
                        color: Color(0x1A000000), blurRadius: 6, offset: Offset(0, 2))],
                  ),
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Row(children: [
                      Icon(_plugIcons[i], color: color, size: 20),
                      const Spacer(),
                      AnimatedContainer(
                        duration: const Duration(milliseconds: 200),
                        width: 32, height: 32,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle, color: Colors.white,
                          border: Border.all(color: color, width: 2),
                        ),
                        child: Icon(Icons.power_settings_new, color: color, size: 18),
                      ),
                    ]),
                    const SizedBox(height: 8),
                    Text(_plugLabels[i], style: TextStyle(
                        color: color, fontSize: 13, fontWeight: FontWeight.w700)),
                    Text(isOn ? 'ON' : 'OFF',
                        style: TextStyle(color: color, fontSize: 11)),
                  ]),
                ),
              );
            }),
          ),
        ),

        const SizedBox(height: 20),

        // All ON / All OFF
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 20),
          child: Row(children: [
            Expanded(
              child: GestureDetector(
                onTap: onAllOn,
                child: Container(
                  height: 48,
                  decoration: BoxDecoration(
                    color: const Color(0xFF5ACB5A).withOpacity(0.12),
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(color: const Color(0xFF5ACB5A), width: 1.5),
                  ),
                  child: const Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                    Icon(Icons.flash_on, color: Color(0xFF5ACB5A), size: 18),
                    SizedBox(width: 6),
                    Text("All ON", style: TextStyle(
                        color: Color(0xFF5ACB5A), fontWeight: FontWeight.w700)),
                  ]),
                ),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: GestureDetector(
                onTap: onAllOff,
                child: Container(
                  height: 48,
                  decoration: BoxDecoration(
                    color: const Color(0xFFE86B6B).withOpacity(0.1),
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(color: const Color(0xFFE86B6B), width: 1.5),
                  ),
                  child: const Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                    Icon(Icons.flash_off, color: Color(0xFFE86B6B), size: 18),
                    SizedBox(width: 6),
                    Text("All OFF", style: TextStyle(
                        color: Color(0xFFE86B6B), fontWeight: FontWeight.w700)),
                  ]),
                ),
              ),
            ),
          ]),
        ),

        const SizedBox(height: 16),

        // State indicator
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 20),
          child: Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: const Color(0xFF4B4FA3).withOpacity(0.07),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: const Color(0xFF4B4FA3).withOpacity(0.2)),
            ),
            child: Row(children: [
              const Icon(Icons.info_outline, color: Color(0xFF4B4FA3), size: 16),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  'Sending: ${plugStates.map((s) => s ? "1" : "0").join()}'
                  '  (Plug 1  Plug 2  Plug 3  Plug 4)',
                  style: const TextStyle(color: Color(0xFF4B4FA3), fontSize: 12),
                ),
              ),
            ]),
          ),
        ),
      ]),
    );
  }
}
