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
  String _lastEvent = 'HTTP download server and FTP server are stopped.';
  String? _downloadDirectory;
  String _httpStatusText = 'HTTP download server is stopped.';
  String _ftpStatusText = 'Loading FTP status...';
  String? _ftpUsername;
  String? _ftpPassword;
  String? _ftpAddress;
  int? _ftpPort;
  bool _httpRunning = false;
  bool _httpBusy = false;
  bool _ftpRunning = false;
  bool _ftpBusy = false;
  bool _isChoosingDirectory = false;
  bool _checkingService = false;
  bool _serviceUnavailableNoted = false;
  StreamSubscription<Map<String, dynamic>?>? _statusSub;
  StreamSubscription<Map<String, dynamic>?>? _httpStatusSub;
  Timer? _batteryTimer;
  Timer? _serviceWatchdogTimer;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _statusSub = FlutterBackgroundService().on('status').listen((data) {
      if (mounted) setState(() => _lastEvent = '${data?['text'] ?? ''}');
    });
    _httpStatusSub = FlutterBackgroundService().on('httpStatus').listen((data) {
      if (!mounted || data == null) return;
      setState(() {
        _httpStatusText =
            '${data['text'] ?? 'HTTP download server status unavailable'}';
        _httpRunning = data['running'] == true;
        final normalizedStatus = _httpStatusText.toLowerCase();
        _httpBusy =
            normalizedStatus.contains('starting') ||
            normalizedStatus.contains('stopping');
      });
    });
    _syncDeviceContext();
    _loadServerSettings();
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
    _httpStatusSub?.cancel();
    _batteryTimer?.cancel();
    _serviceWatchdogTimer?.cancel();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _syncDeviceContext();
      _loadServerSettings();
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

  Future<void> _loadServerSettings() async {
    try {
      final credentials = await downloadStorageChannel
          .invokeMapMethod<String, String>('getFtpCredentials');
      final ftpEnabled = await downloadStorageChannel.invokeMethod<bool>(
        'isFtpEnabled',
      );
      final httpEnabled = await downloadStorageChannel.invokeMethod<bool>(
        'isHttpEnabled',
      );
      final ftpStatus = await downloadStorageChannel
          .invokeMapMethod<dynamic, dynamic>('getNativeFtpStatus');
      final address = await _getLocalLanAddress();
      if (!mounted) return;
      final ftpMessage = ftpStatus == null
          ? null
          : ftpStatus['message']?.toString();
      setState(() {
        _ftpUsername = credentials?['username'];
        _ftpPassword = credentials?['password'];
        _ftpAddress = address;
        _ftpRunning = ftpStatus?['running'] == true;
        final ftpPort = ftpStatus?['port'];
        _ftpPort = _ftpRunning && ftpPort is num ? ftpPort.toInt() : null;
        _ftpStatusText = _ftpRunning
            ? ftpMessage ?? 'FTP server is running.'
            : ftpEnabled == true
            ? 'FTP is enabled but is not currently running.'
            : 'FTP server is stopped.';
        _ftpBusy = false;
      });
      final service = FlutterBackgroundService();
      final serviceRunning = await service.isRunning();
      if (httpEnabled == true && !serviceRunning) {
        _serviceUnavailableNoted =
            await DiagnosticsLogService.recordUnexpectedStopIfMarked();
        final started = await service.startService();
        if (!started && mounted) {
          setState(() {
            _httpStatusText = 'Android did not start the HTTP server service.';
            _httpRunning = false;
            _httpBusy = false;
          });
        }
      } else if (serviceRunning) {
        _serviceUnavailableNoted = false;
        service.invoke(httpEnabled == true ? 'getHttpStatus' : 'stopHttp');
      } else {
        await DiagnosticsLogService.markServiceRunning(false);
      }
      if (mounted) {
        setState(() {
          _httpStatusText = httpEnabled == true
              ? 'HTTP download server is starting...'
              : serviceRunning
              ? 'Stopping HTTP download server...'
              : 'HTTP download server is stopped.';
          if (httpEnabled != true && !serviceRunning) {
            _httpRunning = false;
          }
          _httpBusy = httpEnabled == true ? !_httpRunning : serviceRunning;
        });
      }
    } on PlatformException catch (error) {
      if (mounted) {
        setState(() {
          _ftpStatusText = 'FTP unavailable: ${error.message}';
          _httpStatusText = 'HTTP server unavailable: ${error.message}';
          _ftpBusy = false;
          _httpBusy = false;
        });
      }
    }
  }

  Future<void> _checkReceiverService() async {
    if (_checkingService) return;
    _checkingService = true;
    try {
      final httpEnabled = await downloadStorageChannel.invokeMethod<bool>(
        'isHttpEnabled',
      );
      await _refreshFtpStatus();
      if (httpEnabled != true) {
        _serviceUnavailableNoted = false;
        final serviceRunning = await FlutterBackgroundService().isRunning();
        if (serviceRunning) {
          FlutterBackgroundService().invoke('stopHttp');
          if (mounted) {
            setState(() {
              _httpBusy = true;
              _httpStatusText = 'Stopping HTTP download server...';
            });
          }
        } else if (mounted && (_httpRunning || _httpBusy)) {
          setState(() {
            _httpRunning = false;
            _httpBusy = false;
            _httpStatusText = 'HTTP download server is stopped.';
          });
        }
        return;
      }

      final running = await FlutterBackgroundService().isRunning();
      if (running) {
        _serviceUnavailableNoted = false;
        FlutterBackgroundService().invoke('getHttpStatus');
        return;
      }
      if (_serviceUnavailableNoted) return;

      final logged = await DiagnosticsLogService.recordUnexpectedStopIfMarked();
      _serviceUnavailableNoted = true;
      if (mounted) {
        setState(() {
          _httpRunning = false;
          _httpBusy = false;
          _httpStatusText = logged
              ? 'Receiver service stopped unexpectedly; diagnostics recorded.'
              : 'HTTP service is not running while enabled.';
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

  Future<void> _refreshFtpStatus() async {
    try {
      final status = await downloadStorageChannel
          .invokeMapMethod<dynamic, dynamic>('getNativeFtpStatus');
      if (!mounted || status == null) return;
      final running = status['running'] == true;
      final port = status['port'];
      final message =
          status['message']?.toString() ?? 'FTP status unavailable.';
      setState(() {
        _ftpRunning = running;
        _ftpPort = running && port is num && port.toInt() > 0
            ? port.toInt()
            : null;
        _ftpStatusText = message;
      });
    } on PlatformException catch (error) {
      if (mounted) {
        setState(() {
          _ftpRunning = false;
          _ftpBusy = false;
          _ftpPort = null;
          _ftpStatusText = 'FTP unavailable: ${error.message ?? error.code}';
        });
      }
    }
  }

  Future<void> _startHttpServer() async {
    setState(() {
      _httpBusy = true;
      _httpStatusText = 'Starting HTTP download server...';
    });
    try {
      await downloadStorageChannel.invokeMethod<void>('setHttpEnabled', {
        'enabled': true,
      });
      final service = FlutterBackgroundService();
      if (await service.isRunning()) {
        throw StateError('The HTTP server service is already running.');
      }
      final started = await service.startService();
      if (!started) {
        throw StateError('Android did not start the HTTP server service.');
      }
    } on PlatformException catch (error) {
      await downloadStorageChannel.invokeMethod<void>('setHttpEnabled', {
        'enabled': false,
      });
      if (!mounted) return;
      setState(() {
        _httpBusy = false;
        _httpStatusText =
            'Could not start HTTP server: ${error.message ?? error.code}';
      });
    } on StateError catch (error) {
      await downloadStorageChannel.invokeMethod<void>('setHttpEnabled', {
        'enabled': false,
      });
      if (!mounted) return;
      setState(() {
        _httpBusy = false;
        _httpStatusText = error.message;
      });
    }
  }

  Future<void> _stopHttpServer() async {
    setState(() {
      _httpBusy = true;
      _httpStatusText = 'Stopping HTTP download server...';
    });
    try {
      await downloadStorageChannel.invokeMethod<void>('setHttpEnabled', {
        'enabled': false,
      });
      final service = FlutterBackgroundService();
      if (await service.isRunning()) {
        service.invoke('stopHttp');
      } else if (mounted) {
        setState(() {
          _httpRunning = false;
          _httpBusy = false;
          _httpStatusText = 'HTTP download server is stopped.';
        });
      }
    } on PlatformException catch (error) {
      if (!mounted) return;
      setState(() {
        _httpBusy = false;
        _httpStatusText =
            'Could not stop HTTP server: ${error.message ?? error.code}';
      });
    }
  }

  Future<void> _startFtpServer() async {
    setState(() {
      _ftpBusy = true;
      _ftpStatusText = 'Starting FTP server...';
    });
    try {
      await downloadStorageChannel.invokeMethod<void>('startNativeFtpService');
      String lastMessage = 'Native FTP server did not start.';
      for (var attempt = 0; attempt < 40; attempt++) {
        final status = await downloadStorageChannel
            .invokeMapMethod<dynamic, dynamic>('getNativeFtpStatus');
        if (status?['running'] == true && status?['port'] is num) {
          await _refreshFtpStatus();
          return;
        }
        lastMessage = status?['message']?.toString() ?? lastMessage;
        await Future<void>.delayed(const Duration(milliseconds: 250));
      }
      throw StateError(lastMessage);
    } on PlatformException catch (error) {
      if (!mounted) return;
      setState(() {
        _ftpBusy = false;
        _ftpStatusText =
            'Could not start FTP server: ${error.message ?? error.code}';
      });
    } on StateError catch (error) {
      if (!mounted) return;
      setState(() {
        _ftpBusy = false;
        _ftpStatusText = error.message;
      });
    } finally {
      if (mounted) {
        await _refreshFtpStatus();
        if (mounted) setState(() => _ftpBusy = false);
      }
    }
  }

  Future<void> _stopFtpServer() async {
    setState(() {
      _ftpBusy = true;
      _ftpStatusText = 'Stopping FTP server...';
    });
    try {
      await downloadStorageChannel.invokeMethod<void>('stopNativeFtpService');
      await _refreshFtpStatus();
      if (mounted) setState(() => _ftpBusy = false);
    } on PlatformException catch (error) {
      if (!mounted) return;
      setState(() {
        _ftpBusy = false;
        _ftpStatusText =
            'Could not stop FTP server: ${error.message ?? error.code}';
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
                  _httpRunning || _ftpRunning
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
                          'HTTP download server',
                          style: Theme.of(context).textTheme.titleLarge,
                        ),
                        const SizedBox(height: 8),
                        Text(_httpStatusText),
                        const SizedBox(height: 12),
                        FilledButton.icon(
                          onPressed: _httpBusy
                              ? null
                              : _httpRunning
                              ? _stopHttpServer
                              : _startHttpServer,
                          icon: Icon(
                            _httpRunning
                                ? Icons.stop_circle_outlined
                                : Icons.play_circle_outline,
                          ),
                          label: Text(
                            _httpBusy
                                ? 'Please wait...'
                                : _httpRunning
                                ? 'Stop HTTP server'
                                : 'Start HTTP server',
                          ),
                        ),
                      ],
                    ),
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
                          'FTP runs independently from the HTTP download server. '
                          'For Xiaomi/MIUI, allow Autostart and set Battery saver to No restrictions. '
                          'FTP is unencrypted; use a trusted network.',
                          style: TextStyle(color: Colors.deepOrange),
                        ),
                        const SizedBox(height: 12),
                        FilledButton.icon(
                          onPressed: _ftpBusy
                              ? null
                              : _ftpRunning
                              ? _stopFtpServer
                              : _startFtpServer,
                          icon: Icon(
                            _ftpRunning
                                ? Icons.stop_circle_outlined
                                : Icons.play_circle_outline,
                          ),
                          label: Text(
                            _ftpBusy
                                ? 'Please wait...'
                                : _ftpRunning
                                ? 'Stop FTP server'
                                : 'Start FTP server',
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
