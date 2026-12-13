import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:permission_handler/permission_handler.dart';

import '../main.dart';
import '../services/bluetooth_le_service.dart';
import '../services/mock_bluetooth_service.dart';
import 'device_screen.dart';
import 'settings_screen.dart';

class DevicesScreen extends StatefulWidget {
  const DevicesScreen({super.key});

  @override
  State<DevicesScreen> createState() => _DevicesScreenState();
}

class _DevicesScreenState extends State<DevicesScreen>
    with WidgetsBindingObserver {
  final BluetoothLeService _bluetoothService = BluetoothLeService();

  List<BluetoothDevice> _bondedDevices = [];
  List<ScanResult> _scanResults = [];

  bool _isBluetoothOn = false;
  BluetoothAdapterState _adapterState = BluetoothAdapterState.unknown;
  bool _isScanning = false;
  bool _isLoading = true;

  /// Why scanning can't work right now (missing permission, last scan
  /// refused), shown as a banner above the device list. Null when fine.
  String? _problem;

  /// True when this Android device won't report scan results because the
  /// Location switch is off.
  bool _locationOff = false;

  StreamSubscription<List<ScanResult>>? _scanSubscription;
  StreamSubscription<bool>? _isScanningSubscription;
  StreamSubscription<BluetoothAdapterState>? _adapterStateSubscription;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _initBluetooth();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _scanSubscription?.cancel();
    _isScanningSubscription?.cancel();
    _adapterStateSubscription?.cancel();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Coming back from app settings: pick up a newly granted permission.
    if (state != AppLifecycleState.resumed) return;
    if (_problem != null) _checkPermissions(request: false);
    if (_locationOff) _checkLocationSwitch(rescanIfOn: true);
  }

  /// Updates the Location warning. With [rescanIfOn], starts a fresh scan
  /// when Location has just been turned on and no scan is running (a scan
  /// that is still running resumes by itself).
  Future<void> _checkLocationSwitch({bool rescanIfOn = false}) async {
    final off = await BluetoothLeService.isLocationSwitchOff();
    if (!mounted) return;
    final turnedOn = _locationOff && !off;
    setState(() => _locationOff = off);
    if (turnedOn && rescanIfOn && !_isScanning && _isBluetoothOn) {
      _startScan();
    }
  }

  Future<void> _initBluetooth() async {
    setState(() => _isLoading = true);

    await _checkPermissions(request: true);
    await _checkLocationSwitch();

    // Check if Bluetooth is supported
    final isSupported = await _bluetoothService.isSupported;
    if (!isSupported) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Bluetooth is not supported on this device'),
          ),
        );
      }
      setState(() => _isLoading = false);
      return;
    }

    // Listen for adapter state changes
    _adapterStateSubscription = FlutterBluePlus.adapterState.listen((state) {
      if (mounted) {
        setState(() {
          _adapterState = state;
          _isBluetoothOn = state == BluetoothAdapterState.on;
        });
        if (_isBluetoothOn) {
          _loadBondedDevices();
        }
      }
    });

    _isBluetoothOn = await _bluetoothService.isOn;

    if (_isBluetoothOn) {
      await _loadBondedDevices();
    }

    setState(() => _isLoading = false);
  }

  /// Requests (or, with [request] false, just re-checks) the permissions
  /// scanning needs on this platform, and records a problem if any are
  /// missing.
  Future<void> _checkPermissions({required bool request}) async {
    String? problem;
    if (Platform.isAndroid) {
      // Android 12+ needs "Nearby devices" (scan + connect) and no location.
      // Android 11 and older have no such permission and need location.
      final modern = await BluetoothLeService.androidSdkInt() >= 31;
      final permissions = modern
          ? [Permission.bluetoothScan, Permission.bluetoothConnect]
          : [Permission.locationWhenInUse];
      final statuses = request
          ? await permissions.request()
          : {for (final p in permissions) p: await p.status};
      final missing = statuses.values.any((s) => !s.isGranted && !s.isLimited);
      if (missing) {
        problem = modern
            ? 'WhalePi needs the "Nearby devices" permission to find '
                  'Bluetooth devices. Allow it in app settings.'
            : 'WhalePi needs Location permission to find Bluetooth devices '
                  'on this version of Android. Allow it in app settings.';
      }
    } else if (Platform.isIOS && request) {
      // iOS reports a refusal through the adapter state (unauthorized),
      // which the body handles, so the result isn't needed here.
      await Permission.bluetooth.request();
    }
    // macOS: permissions handled via entitlements, no runtime request needed
    if (mounted) setState(() => _problem = problem);
  }

  Future<void> _loadBondedDevices() async {
    if (Platform.isAndroid) {
      final devices = await _bluetoothService.getBondedDevices();
      setState(() {
        _bondedDevices = devices;
      });
    }
  }

  Future<void> _enableBluetooth() async {
    if (Platform.isAndroid) {
      try {
        await _bluetoothService.turnOn();
      } catch (e) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('Failed to enable Bluetooth: $e')),
          );
        }
      }
    } else {
      // On iOS/macOS, direct user to settings
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Please enable Bluetooth in System Settings'),
          ),
        );
      }
    }
  }

  Future<void> _startScan() async {
    await _scanSubscription?.cancel();
    await _isScanningSubscription?.cancel();
    setState(() {
      _isScanning = true;
      _scanResults.clear();
      _problem = null;
    });

    unawaited(_checkLocationSwitch());

    _scanSubscription = _bluetoothService.scanResults.listen((results) {
      if (mounted) setState(() => _scanResults = _whalePiFirst(results));
    }, onError: (Object error) => _onScanFailed(error));

    try {
      await _bluetoothService.startScan(timeout: const Duration(seconds: 15));
    } catch (e) {
      _onScanFailed(e);
      return;
    }

    _isScanningSubscription = FlutterBluePlus.isScanning.listen((scanning) {
      if (mounted && !scanning && _isScanning) {
        setState(() => _isScanning = false);
      }
    });
  }

  void _onScanFailed(Object error) {
    debugPrint('Scan failed: $error');
    if (!mounted) return;
    setState(() {
      _isScanning = false;
      _problem = BluetoothLeService.describeScanError(error);
    });
  }

  /// Puts WhalePi devices at the top, otherwise keeping the plugin's order so
  /// the list doesn't jump around as signal strengths change.
  static List<ScanResult> _whalePiFirst(List<ScanResult> results) => [
    ...results.where(BluetoothLeService.isWhalePi),
    ...results.where((r) => !BluetoothLeService.isWhalePi(r)),
  ];

  void _stopScan() async {
    await _scanSubscription?.cancel();
    await _isScanningSubscription?.cancel();
    await _bluetoothService.stopScan();
    setState(() => _isScanning = false);
  }

  void _connectToDevice(BluetoothDevice device) {
    _stopScan();
    Navigator.push(
      context,
      MaterialPageRoute(builder: (context) => DeviceScreen(device: device)),
    );
  }

  void _openBluetoothSettings() {
    if (Platform.isAndroid) {
      // Open Android Bluetooth settings
      openAppSettings();
    } else {
      // On iOS/macOS, show message
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Open System Preferences > Bluetooth')),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Row(
          children: [
            const Text('> BLE_DEVICES'),
            if (TestMode.isEnabled) ...[
              const SizedBox(width: 8),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                decoration: BoxDecoration(
                  color: TerminalColors.yellow,
                  borderRadius: BorderRadius.circular(4),
                ),
                child: const Text(
                  'TEST',
                  style: TextStyle(
                    fontSize: 10,
                    color: TerminalColors.background,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
            ],
          ],
        ),
        actions: [
          IconButton(
            icon: Icon(
              Icons.science,
              color: TestMode.isEnabled ? TerminalColors.yellow : null,
            ),
            onPressed: () {
              setState(() => TestMode.toggle());
              ScaffoldMessenger.of(context).showSnackBar(
                SnackBar(
                  content: Text(
                    TestMode.isEnabled
                        ? 'Test mode enabled - connect to "WhalePi Simulator"'
                        : 'Test mode disabled',
                  ),
                  duration: const Duration(seconds: 2),
                ),
              );
            },
            tooltip: 'Toggle Test Mode',
          ),
          if (_isScanning)
            IconButton(
              icon: const Icon(Icons.stop),
              onPressed: _stopScan,
              tooltip: 'Stop Scan',
            )
          else
            IconButton(
              icon: const Icon(Icons.search),
              onPressed: _isBluetoothOn || TestMode.isEnabled
                  ? _startScan
                  : null,
              tooltip: 'Scan for Devices',
            ),
          IconButton(
            icon: const Icon(Icons.refresh),
            onPressed: _isBluetoothOn ? _loadBondedDevices : null,
            tooltip: 'Refresh',
          ),
          IconButton(
            icon: const Icon(Icons.tune),
            onPressed: () => Navigator.push(
              context,
              MaterialPageRoute(builder: (_) => const SettingsScreen()),
            ),
            tooltip: 'App Settings',
          ),
          IconButton(
            icon: const Icon(Icons.settings),
            onPressed: _openBluetoothSettings,
            tooltip: 'Bluetooth Settings',
          ),
        ],
      ),
      body: _buildBody(),
    );
  }

  Widget _buildBody() {
    final body = _buildDeviceBody();
    if (TestMode.isEnabled) return body;
    final banner = _problem != null
        ? _buildProblemBanner(_problem!)
        : _locationOff
        ? _buildProblemBanner(
            'Location is off. This device won\'t find Bluetooth devices '
            'until Location is turned on. The app doesn\'t use your location.',
            action: 'TURN ON',
            onAction: BluetoothLeService.openLocationSettings,
          )
        : null;
    if (banner == null) return body;
    return Column(
      children: [
        banner,
        Expanded(child: body),
      ],
    );
  }

  Widget _buildProblemBanner(
    String message, {
    String action = 'SETTINGS',
    VoidCallback onAction = _openAppSettings,
  }) {
    const color = TerminalColors.red;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(16, 12, 8, 12),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        border: Border(bottom: BorderSide(color: color.withValues(alpha: 0.6))),
      ),
      child: Row(
        children: [
          const Icon(Icons.warning_amber, color: color, size: 20),
          const SizedBox(width: 12),
          Expanded(
            child: Text(
              message,
              style: const TextStyle(
                fontFamily: 'monospace',
                fontSize: 12,
                color: TerminalColors.text,
              ),
            ),
          ),
          TextButton(onPressed: onAction, child: Text(action)),
        ],
      ),
    );
  }

  static void _openAppSettings() => openAppSettings();

  Widget _buildDeviceBody() {
    if (_isLoading && !TestMode.isEnabled) {
      return const Center(child: CircularProgressIndicator());
    }

    // In test mode, show test device even if Bluetooth is off
    if (TestMode.isEnabled) {
      return _buildTestModeBody();
    }

    if (_adapterState == BluetoothAdapterState.unauthorized) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              const Icon(
                Icons.bluetooth_disabled,
                size: 64,
                color: TerminalColors.red,
              ),
              const SizedBox(height: 16),
              const Text(
                '[ERROR] Bluetooth permission denied',
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 16,
                  fontFamily: 'monospace',
                  color: TerminalColors.red,
                ),
              ),
              const SizedBox(height: 8),
              const Text(
                'Allow Bluetooth for WhalePi in Settings to find devices.',
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontFamily: 'monospace',
                  color: TerminalColors.grey,
                ),
              ),
              const SizedBox(height: 24),
              ElevatedButton.icon(
                onPressed: openAppSettings,
                icon: const Icon(Icons.settings),
                label: const Text('OPEN SETTINGS'),
              ),
            ],
          ),
        ),
      );
    }

    if (!_isBluetoothOn) {
      return Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            const Icon(
              Icons.bluetooth_disabled,
              size: 64,
              color: TerminalColors.red,
            ),
            const SizedBox(height: 16),
            const Text(
              '[ERROR] Bluetooth disabled',
              style: TextStyle(
                fontSize: 16,
                fontFamily: 'monospace',
                color: TerminalColors.red,
              ),
            ),
            const SizedBox(height: 24),
            ElevatedButton.icon(
              onPressed: _enableBluetooth,
              icon: const Icon(Icons.bluetooth),
              label: const Text('ENABLE'),
            ),
            const SizedBox(height: 16),
            TextButton.icon(
              onPressed: () => setState(() => TestMode.enable()),
              icon: const Icon(Icons.science, size: 16),
              label: const Text(
                'Use Test Mode',
                style: TextStyle(fontSize: 12),
              ),
            ),
          ],
        ),
      );
    }

    if (_bondedDevices.isEmpty && _scanResults.isEmpty) {
      return Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            const Icon(
              Icons.bluetooth_searching,
              size: 64,
              color: TerminalColors.primary,
            ),
            const SizedBox(height: 16),
            const Text(
              '> No devices found',
              style: TextStyle(fontSize: 16, fontFamily: 'monospace'),
            ),
            const SizedBox(height: 8),
            const Text(
              '  Run scan to discover\n  nearby BLE devices...',
              textAlign: TextAlign.left,
              style: TextStyle(
                fontFamily: 'monospace',
                color: TerminalColors.grey,
              ),
            ),
            const SizedBox(height: 24),
            ElevatedButton.icon(
              onPressed: _startScan,
              icon: const Icon(Icons.search),
              label: const Text('SCAN'),
            ),
          ],
        ),
      );
    }

    return RefreshIndicator(
      onRefresh: () async {
        await _loadBondedDevices();
        _startScan();
      },
      child: ListView(
        children: [
          if (_bondedDevices.isNotEmpty) ...[
            _buildSectionHeader('Paired Devices'),
            ..._bondedDevices.map((device) => _buildBondedDeviceTile(device)),
          ],
          if (_scanResults.isNotEmpty) ...[
            _buildSectionHeader('Discovered Devices'),
            ..._scanResults.map((result) => _buildScanResultTile(result)),
          ],
          if (_isScanning) ...[
            const SizedBox(height: 16),
            const Center(
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
                  SizedBox(width: 12),
                  Text(
                    '> Scanning...',
                    style: TextStyle(fontFamily: 'monospace'),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 16),
          ],
        ],
      ),
    );
  }

  Widget _buildSectionHeader(String title) {
    return Container(
      color: TerminalColors.surfaceLight,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      child: Text(
        '# $title',
        style: const TextStyle(
          fontWeight: FontWeight.bold,
          fontFamily: 'monospace',
          color: TerminalColors.cyan,
        ),
      ),
    );
  }

  Widget _buildBondedDeviceTile(BluetoothDevice device) {
    return ListTile(
      leading: const Text(
        '>',
        style: TextStyle(
          fontFamily: 'monospace',
          color: TerminalColors.primary,
        ),
      ),
      title: Text(
        device.platformName.isNotEmpty ? device.platformName : 'Unknown',
        style: const TextStyle(fontFamily: 'monospace'),
      ),
      subtitle: Text(
        device.remoteId.str,
        style: const TextStyle(
          fontFamily: 'monospace',
          fontSize: 12,
          color: TerminalColors.grey,
        ),
      ),
      trailing: const Text(
        '[PAIRED]',
        style: TextStyle(
          fontFamily: 'monospace',
          fontSize: 10,
          color: TerminalColors.cyan,
        ),
      ),
      onTap: () => _connectToDevice(device),
    );
  }

  Widget _buildScanResultTile(ScanResult result) {
    final device = result.device;
    final rssi = result.rssi;
    final advertisementName = result.advertisementData.advName;
    final isWhalePi = BluetoothLeService.isWhalePi(result);
    final displayName = advertisementName.isNotEmpty
        ? advertisementName
        : (device.platformName.isNotEmpty
              ? device.platformName
              : (isWhalePi ? 'WhalePi' : 'Unknown'));

    return ListTile(
      leading: isWhalePi
          ? const Icon(Icons.graphic_eq, color: TerminalColors.accent)
          : const Text(
              '>',
              style: TextStyle(
                fontFamily: 'monospace',
                color: TerminalColors.primary,
              ),
            ),
      title: Text(
        displayName,
        style: TextStyle(
          fontFamily: 'monospace',
          fontWeight: isWhalePi ? FontWeight.bold : FontWeight.normal,
          color: isWhalePi ? TerminalColors.accent : null,
        ),
      ),
      subtitle: Text(
        isWhalePi ? 'WhalePi  ${device.remoteId.str}' : device.remoteId.str,
        style: const TextStyle(
          fontFamily: 'monospace',
          fontSize: 12,
          color: TerminalColors.grey,
        ),
      ),
      trailing: Text(
        '${rssi}dBm',
        style: TextStyle(
          fontFamily: 'monospace',
          fontSize: 12,
          color: _getRssiColor(rssi),
        ),
      ),
      onTap: () => _connectToDevice(device),
    );
  }

  Color _getRssiColor(int rssi) {
    if (rssi >= -50) return TerminalColors.accent;
    if (rssi >= -70) return TerminalColors.yellow;
    return TerminalColors.red;
  }

  Widget _buildTestModeBody() {
    return ListView(
      children: [
        _buildSectionHeader('Test Mode'),
        _buildTestDeviceTile(),
        const SizedBox(height: 16),
        if (_isBluetoothOn &&
            (_bondedDevices.isNotEmpty || _scanResults.isNotEmpty)) ...[
          if (_bondedDevices.isNotEmpty) ...[
            _buildSectionHeader('Paired Devices'),
            ..._bondedDevices.map((device) => _buildBondedDeviceTile(device)),
          ],
          if (_scanResults.isNotEmpty) ...[
            _buildSectionHeader('Discovered Devices'),
            ..._scanResults.map((result) => _buildScanResultTile(result)),
          ],
        ],
      ],
    );
  }

  Widget _buildTestDeviceTile() {
    return ListTile(
      leading: const Icon(Icons.science, color: TerminalColors.yellow),
      title: const Text(
        'WhalePi Simulator',
        style: TextStyle(fontFamily: 'monospace', fontWeight: FontWeight.bold),
      ),
      subtitle: const Text(
        'TEST-MODE-DEVICE',
        style: TextStyle(
          fontFamily: 'monospace',
          fontSize: 12,
          color: TerminalColors.grey,
        ),
      ),
      trailing: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        decoration: BoxDecoration(
          border: Border.all(color: TerminalColors.yellow),
          borderRadius: BorderRadius.circular(4),
        ),
        child: const Text(
          'SIMULATOR',
          style: TextStyle(
            fontFamily: 'monospace',
            fontSize: 10,
            color: TerminalColors.yellow,
          ),
        ),
      ),
      onTap: _connectToTestDevice,
    );
  }

  void _connectToTestDevice() {
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (context) =>
            const DeviceScreen(device: null, isTestMode: true),
      ),
    );
  }
}
