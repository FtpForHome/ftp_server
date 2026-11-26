import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_background_service/flutter_background_service.dart';
import 'package:material_ui/material_ui.dart';

import '../app_config.dart';
import '../models/battery_info.dart';
import '../services/diagnostics_log_service.dart';
import '../services/ftp_server.dart';
import '../utils/network_utils.dart';
import 'diagnostics_log_page.dart';

class _ReceiverLogo extends StatelessWidget {
  const _ReceiverLogo();

  @override
  Widget build(BuildContext context) {
    return Semantics(
      label: 'Media receiver logo',
      image: true,
      child: SizedBox(
        width: 96,
        height: 96,
        child: Stack(
          children: [
            Container(
              width: 88,
              height: 88,
              decoration: const BoxDecoration(
                shape: BoxShape.circle,
                gradient: LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                  colors: [Color(0xFF0F766E), Color(0xFF2DD4BF)],
                ),
                boxShadow: [
                  BoxShadow(
                    color: Color(0x3314B8A6),
                    blurRadius: 20,
                    offset: Offset(0, 8),
                  ),
                ],
              ),
              child: const Icon(
                Icons.wifi_tethering_rounded,
                color: Colors.white,
                size: 50,
              ),
            ),
            Positioned(
              right: 0,
              bottom: 0,
              child: Container(
                width: 36,
                height: 36,
                decoration: BoxDecoration(
                  color: const Color(0xFFF0FDFA),
                  shape: BoxShape.circle,
                  border: Border.all(color: Colors.white, width: 3),
                  boxShadow: const [
                    BoxShadow(
                      color: Color(0x260F766E),
                      blurRadius: 8,
                      offset: Offset(0, 3),
                    ),
                  ],
                ),
                child: const Icon(
                  Icons.play_arrow_rounded,
                  color: Color(0xFF0F766E),
                  size: 25,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class ReceiverHomePage extends StatefulWidget {
  const ReceiverHomePage({super.key});
  @override
  State<ReceiverHomePage> createState() => _ReceiverHomePageState();
}

class _ReceiverHomePageState extends State<ReceiverHomePage>
    with WidgetsBindingObserver {
  String _lastEvent = 'HTTP and FTP servers are stopped.';
  String? _downloadDirectory;
  String _ftpStatusText = 'Loading FTP status...';
  String? _ftpUsername;
  String? _ftpPassword;
  String? _ftpAddress;
  int? _ftpPort;
  bool _ftpRunning = false;
  bool _ftpBusy = false;
  bool _isChoosingDirectory = false;
  bool _checkingService = false;
  bool _serviceUnavailableNoted = false;
  StreamSubscription<Map<String, dynamic>?>? _statusSub;
  StreamSubscription<Map<String, dynamic>?>? _ftpStatusSub;
  Timer? _batteryTimer;
  Timer? _serviceWatchdogTimer;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _statusSub = FlutterBackgroundService().on('status').listen((data) {
      if (mounted) setState(() => _lastEvent = '${data?['text'] ?? ''}');
    });
    _ftpStatusSub = FlutterBackgroundService().on('ftpStatus').listen((data) {
      if (!mounted || data == null) return;
      setState(() {
        _ftpStatusText = '${data['text'] ?? 'FTP status unavailable'}';
        _ftpRunning = data['running'] == true;
        _ftpPort = data['port'] is num ? (data['port'] as num).toInt() : null;
        final normalizedStatus = _ftpStatusText.toLowerCase();
        _ftpBusy =
            normalizedStatus.contains('starting') ||
            normalizedStatus.contains('stopping');
      });
    });
    _syncDeviceContext();
    _loadFtpSettings();
    _batteryTimer = Timer.periodic(
      const Duration(seconds: 10),
      (_) => _refreshBatteryInfo(),
    );
    _serviceWatchdogTimer = Timer.periodic(
      const Duration(seconds: 15),
      (_) => _checkReceiverService(),
    );
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _statusSub?.cancel();
    _ftpStatusSub?.cancel();
    _batteryTimer?.cancel();
    _serviceWatchdogTimer?.cancel();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _syncDeviceContext();
      _loadFtpSettings();
    }
  }

  Future<void> _syncDeviceContext() async {
    try {
      final filesDir = await deviceChannel.invokeMethod<String>('getFilesDir');
      if (filesDir != null && filesDir.isNotEmpty) {
        FlutterBackgroundService().invoke('setFilesDir', {'path': filesDir});
      }
    } catch (_) {}
    try {
      final downloadDirectory = await deviceChannel.invokeMethod<String>(
        'getDownloadDirectory',
      );
      if (downloadDirectory != null && downloadDirectory.isNotEmpty) {
        if (mounted) {
          setState(() => _downloadDirectory = downloadDirectory);
        }
        FlutterBackgroundService().invoke('setMoviesDir', {
          'path': downloadDirectory,
        });
      }
    } on PlatformException catch (error) {
      if (mounted) {
        setState(() {
          _lastEvent =
              'Could not load the download folder: ${error.message ?? error.code}';
        });
      }
    }
    await _refreshBatteryInfo();
  }

  Future<void> _loadFtpSettings() async {
    try {
      final credentials = await downloadStorageChannel
          .invokeMapMethod<String, String>('getFtpCredentials');
      final enabled = await downloadStorageChannel.invokeMethod<bool>(
        'isFtpEnabled',
      );
      final address = await _getLocalLanAddress();
      if (!mounted) return;
      setState(() {
        _ftpUsername = credentials?['username'];
        _ftpPassword = credentials?['password'];
        _ftpAddress = address;
        _ftpStatusText = enabled == true
            ? 'HTTP and FTP servers are starting...'
            : 'HTTP and FTP servers stopped.';
        _ftpBusy = enabled == true;
      });
      final service = FlutterBackgroundService();
      final serviceRunning = await service.isRunning();
      if (enabled == true && !serviceRunning) {
        _serviceUnavailableNoted =
            await DiagnosticsLogService.recordUnexpectedStopIfMarked();
        await service.startService();
      } else if (serviceRunning) {
        _serviceUnavailableNoted = false;
        service.invoke('getFtpStatus');
      } else {
        await DiagnosticsLogService.markServiceRunning(false);
      }
    } on PlatformException catch (error) {
      if (mounted) {
        setState(() => _ftpStatusText = 'FTP unavailable: ${error.message}');
      }
    }
  }

  Future<void> _checkReceiverService() async {
    if (_checkingService) return;
    _checkingService = true;
    try {
      final enabled = await downloadStorageChannel.invokeMethod<bool>(
        'isFtpEnabled',
      );
      if (enabled != true) {
        _serviceUnavailableNoted = false;
        return;
      }

      final running = await FlutterBackgroundService().isRunning();
      if (running) {
        _serviceUnavailableNoted = false;
        return;
      }
      if (_serviceUnavailableNoted) return;

      final logged = await DiagnosticsLogService.recordUnexpectedStopIfMarked();
      _serviceUnavailableNoted = true;
      if (mounted) {
        setState(() {
          _ftpRunning = false;
          _ftpBusy = false;
          _ftpPort = null;
          _ftpStatusText = logged
              ? 'Receiver service stopped unexpectedly; diagnostics recorded.'
              : 'Receiver service is not running while FTP is enabled.';
        });
      }
    } on PlatformException catch (error) {
      await DiagnosticsLogService.record(
        'receiver_watchdog_check_failed',
        details: {'error': error.message ?? error.code},
      );
    } finally {
      _checkingService = false;
    }
  }

  Future<String?> _getLocalLanAddress() async {
    try {
      final interfaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
        includeLoopback: false,
      );
      for (final interface in interfaces) {
        for (final address in interface.addresses) {
          if (isPrivateLanIp(address)) return address.address;
        }
      }
    } on SocketException {
      return null;
    }
    return null;
  }

  Future<void> _startServers() async {
    setState(() {
      _ftpBusy = true;
      _ftpStatusText = 'Starting HTTP and FTP servers...';
    });
    try {
      await downloadStorageChannel.invokeMethod<void>('setFtpEnabled', {
        'enabled': true,
      });
      final service = FlutterBackgroundService();
      if (await service.isRunning()) {
        service.invoke('startServers');
      } else {
        final started = await service.startService();
        if (!started) {
          throw StateError('Android did not start the background service.');
        }
      }
    } on PlatformException catch (error) {
      if (!mounted) return;
      setState(() {
        _ftpBusy = false;
        _ftpStatusText = 'Could not start services: ${error.message}';
      });
    } on StateError catch (error) {
      if (!mounted) return;
      setState(() {
        _ftpBusy = false;
        _ftpStatusText = error.message;
      });
    }
  }

  Future<void> _stopServers() async {
    setState(() {
      _ftpBusy = true;
      _ftpStatusText = 'Stopping HTTP and FTP servers...';
    });
    try {
      final service = FlutterBackgroundService();
      if (await service.isRunning()) {
        service.invoke('stopServers');
      } else {
        await DiagnosticsLogService.record(
          'servers_stop_requested',
          details: {
            'reason': 'Stop requested by the user while the receiver service was not running.',
          },
        );
        await DiagnosticsLogService.markServiceRunning(false);
        await downloadStorageChannel.invokeMethod<void>('setFtpEnabled', {
          'enabled': false,
        });
        if (mounted) {
          setState(() {
            _ftpRunning = false;
            _ftpBusy = false;
            _ftpPort = null;
            _ftpStatusText = 'HTTP and FTP servers stopped.';
          });
        }
      }
    } on PlatformException catch (error) {
      if (!mounted) return;
      setState(() {
        _ftpBusy = false;
        _ftpStatusText = 'Could not stop services: ${error.message}';
      });
    }
  }

  Future<void> _selectDownloadDirectory() async {
    setState(() => _isChoosingDirectory = true);
    try {
      final path = await deviceChannel.invokeMethod<String>(
        'pickDownloadDirectory',
      );
      if (path != null && path.isNotEmpty) {
        FlutterBackgroundService().invoke('setMoviesDir', {'path': path});
        if (mounted) {
          setState(() => _downloadDirectory = path);
        }
      }
    } on PlatformException catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              error.message ?? 'Could not use the selected folder.',
            ),
          ),
        );
      }
    } finally {
      if (mounted) {
        setState(() => _isChoosingDirectory = false);
      }
    }
  }

  Future<void> _refreshBatteryInfo() async {
    try {
      final raw = await deviceChannel.invokeMethod<Map<dynamic, dynamic>>(
        'getBatteryInfo',
      );
      final parsed = BatteryInfo.fromMap(raw);
      if (parsed != null) {
        FlutterBackgroundService().invoke('batteryUpdate', {
          'level': parsed.level,
          'isCharging': parsed.isCharging,
          'updatedAtMs': parsed.updatedAtMs,
        });
      }
    } catch (_) {}
  }

  String _displayDownloadDirectory(String path) {
    const deviceStoragePath = '/storage/emulated/0';
    if (path == deviceStoragePath) return 'Device';
    if (path.startsWith('$deviceStoragePath/')) {
      return 'Device${path.substring(deviceStoragePath.length)}';
    }
    return path;
  }

  @override
  Widget build(BuildContext context) {
    final downloadDirectory = _downloadDirectory;
    final ftpEndpoint = _ftpAddress == null || _ftpPort == null
        ? 'Primary port: ${FtpServer.primaryControlPort} '
              '(alternate ${FtpServer.alternateControlPort})'
        : 'ftp://${_ftpAddress!}:$_ftpPort/';
    return Scaffold(
      appBar: AppBar(
        title: const Text('Old Phone Receiver'),
        actions: [
          IconButton(
            tooltip: 'App diagnostics',
            icon: const Icon(Icons.receipt_long_outlined),
            onPressed: () {
              Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => const DiagnosticsLogPage(),
                ),
              );
            },
          ),
        ],
      ),
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 520),
            child: Column(
              children: [
                const _ReceiverLogo(),
                const SizedBox(height: 16),
                Text(
                  _ftpRunning
                      ? 'Receiver Running in Background'
                      : 'Receiver Ready',
                  style: const TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                const SizedBox(height: 8),
                Text(
                  'Saves to: ${downloadDirectory == null ? 'Loading folder...' : _displayDownloadDirectory(downloadDirectory)}',
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 8),
                OutlinedButton.icon(
                  onPressed: _isChoosingDirectory
                      ? null
                      : _selectDownloadDirectory,
                  icon: const Icon(Icons.folder_open),
                  label: Text(
                    _isChoosingDirectory
                        ? 'Choosing folder...'
                        : 'Choose download folder',
                  ),
                ),
                const SizedBox(height: 12),
                Card(
                  child: Padding(
                    padding: const EdgeInsets.all(16),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Text(
                          'FTP server',
                          style: Theme.of(context).textTheme.titleLarge,
                        ),
                        const SizedBox(height: 8),
                        Text(_ftpStatusText),
                        const SizedBox(height: 8),
                        SelectableText(ftpEndpoint),
                        Text(
                          'Passive data ports: ${FtpServer.passivePortStart}-'
                          '${FtpServer.passivePortEnd}',
                        ),
                        if (_ftpUsername != null && _ftpPassword != null) ...[
                          const SizedBox(height: 8),
                          SelectableText(
                            'Username: $_ftpUsername\nPassword: $_ftpPassword',
                          ),
                        ],
                        const SizedBox(height: 8),
                        const Text(
                          'The button starts or stops FTP and the download listener together. '
                          'For Xiaomi/MIUI, allow Autostart and set Battery saver to No restrictions. '
                          'FTP is unencrypted; use a trusted network.',
                          style: TextStyle(color: Colors.deepOrange),
                        ),
                        const SizedBox(height: 12),
                        FilledButton.icon(
                          onPressed: _ftpBusy
                              ? null
                              : _ftpRunning
                              ? _stopServers
                              : _startServers,
                          icon: Icon(
                            _ftpRunning
                                ? Icons.stop_circle_outlined
                                : Icons.play_circle_outline,
                          ),
                          label: Text(
                            _ftpBusy
                                ? 'Please wait...'
                                : _ftpRunning
                                ? 'Stop both servers'
                                : 'Start both servers',
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                Text(
                  _lastEvent,
                  textAlign: TextAlign.center,
                  style: const TextStyle(color: Colors.blueGrey),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
