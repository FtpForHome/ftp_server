import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' show DartPluginRegistrant;

import 'package:dio/dio.dart';
import 'package:flutter/services.dart';
import 'package:flutter_background_service/flutter_background_service.dart';

import '../app_config.dart';
import '../models/battery_info.dart';
import '../models/receiver_runtime_state.dart';
import 'diagnostics_log_service.dart';
import '../utils/network_utils.dart';
import 'download_manager.dart';
import 'ftp_server.dart';

int? _detectAndroidUserId() {
  try {
    final lines = File('/proc/self/status').readAsLinesSync();
    for (final line in lines) {
      if (line.startsWith('Uid:')) {
        final parts = line.substring(4).trim().split(RegExp(r'\s+'));
        final uid = int.tryParse(parts.first);
        if (uid != null) {
          return uid ~/ 100000;
        }
      }
    }
  } catch (_) {}
  return null;
}

Future<BatteryInfo?> _readBatteryInfo(ReceiverRuntimeState state) async {
  final candidates = <String>[
    if (state.customFilesDir != null && state.customFilesDir!.isNotEmpty)
      '${state.customFilesDir}/battery_state.json',
  ];

  final userId = _detectAndroidUserId();
  if (userId != null) {
    candidates.add(
      '/data/user/$userId/com.example.ftp_server/files/battery_state.json',
    );
  }
  candidates.add(
    '/data/user/0/com.example.ftp_server/files/battery_state.json',
  );
  candidates.add('/data/data/com.example.ftp_server/files/battery_state.json');

  BatteryInfo? fileBattery;
  for (final path in candidates.toSet()) {
    try {
      final file = File(path);
      if (!await file.exists()) continue;
      final raw = await file.readAsString();
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic>) {
        final parsed = BatteryInfo.fromMap(decoded);
        if (parsed != null) {
          fileBattery = parsed;
          break;
        }
      }
    } catch (_) {}
  }

  final cached = state.cachedBattery;
  if (fileBattery == null) return cached;
  if (cached == null) return fileBattery;
  return fileBattery.updatedAtMs >= cached.updatedAtMs ? fileBattery : cached;
}

Future<void> initReceiverService() async {
  final service = FlutterBackgroundService();
  await service.configure(
    androidConfiguration: AndroidConfiguration(
      onStart: onReceiverStart,
      autoStart: false,
      autoStartOnBoot: false,
      isForegroundMode: true,
      foregroundServiceTypes: [AndroidForegroundType.connectedDevice],
      initialNotificationTitle: 'Media Receiver Active',
      initialNotificationContent: 'HTTP and FTP servers are stopped.',
    ),
    iosConfiguration: IosConfiguration(autoStart: false),
  );
}

@pragma('vm:entry-point')
void onReceiverStart(ServiceInstance service) async {
  DartPluginRegistrant.ensureInitialized();
  await DiagnosticsLogService.recordUnexpectedStopIfMarked();
  await DiagnosticsLogService.record('receiver_service_entrypoint_started');
  final bool shouldRun;
  try {
    shouldRun =
        await downloadStorageChannel.invokeMethod<bool>('isFtpEnabled') ??
        false;
  } on PlatformException catch (error) {
    service.invoke('ftpStatus', {
      'text': 'Could not load server state: ${error.message}',
      'running': false,
      'port': null,
    });
    await DiagnosticsLogService.record(
      'receiver_service_start_failed',
      details: {
        'reason': 'Could not load the saved FTP enabled state.',
        'error': error.message ?? error.code,
      },
    );
    await DiagnosticsLogService.markServiceRunning(false);
    await service.stopSelf();
    return;
  }
  await DiagnosticsLogService.markServiceRunning(true);
  final systemInfo = await DiagnosticsLogService.readSystemInfo();
  await DiagnosticsLogService.record(
    'receiver_service_started',
    details: {'ftpEnabled': shouldRun, ...systemInfo},
  );
  if (!shouldRun) {
    await DiagnosticsLogService.record(
      'receiver_service_stopped',
      details: {'reason': 'FTP was disabled when the service started.'},
    );
    await DiagnosticsLogService.markServiceRunning(false);
    await service.stopSelf();
    return;
  }

  final dio = Dio(
    BaseOptions(
      connectTimeout: const Duration(seconds: 20),
      receiveTimeout: const Duration(seconds: 90),
      followRedirects: true,
    ),
  );
  final runtimeState = ReceiverRuntimeState();
  late final FtpServer ftpServer;
  HttpServer? httpServer;
  RawDatagramSocket? udp;
  Timer? beaconTimer;
  Timer? diagnosticsTimer;
  var servicesRunning = false;
  var stopping = false;
  Future<void> downloadQueue = Future<void>.value();
  final downloadTokens = <CancelToken>{};

  void publishFtpStatus(String text) {
    final previousPort = runtimeState.ftpPort;
    if (text == 'FTP listener closed unexpectedly.') {
      servicesRunning = false;
      unawaited(
        DiagnosticsLogService.record(
          'ftp_server_stopped_unexpectedly',
          details: {'lastKnownPort': previousPort},
        ),
      );
    }
    runtimeState
      ..ftpStatusText = text
      ..ftpPort = ftpServer.activePort;
    unawaited(
      DiagnosticsLogService.record(
        'ftp_status',
        details: {
          'message': text,
          'running': servicesRunning,
          'port': ftpServer.activePort,
        },
      ),
    );
    service.invoke('ftpStatus', {
      'text': !servicesRunning && text.startsWith('FTP server running on port ')
          ? 'Starting HTTP and FTP servers...'
          : text,
      'running': servicesRunning,
      'port': ftpServer.activePort,
    });
    unawaited(
      setServiceNotification(
        service,
        runtimeState,
        'Media Receiver Active',
        'HTTP $kHttpPort ready',
      ),
    );
  }

  ftpServer = FtpServer(
    storage: downloadStorageChannel,
    onStatus: publishFtpStatus,
  );

  service.on('startServers').listen((_) async {
    if (stopping || httpServer == null) return;
    await DiagnosticsLogService.record('servers_restart_requested');
    try {
      await ftpServer.start();
      await downloadStorageChannel.invokeMethod<void>('setFtpEnabled', {
        'enabled': true,
      });
      servicesRunning = true;
      service.invoke('ftpStatus', {
        'text': 'HTTP and FTP servers running.',
        'running': true,
        'port': ftpServer.activePort,
      });
    } catch (error, stackTrace) {
      await DiagnosticsLogService.record(
        'ftp_restart_failed',
        details: {'error': error.toString(), 'stackTrace': '$stackTrace'},
      );
      publishFtpStatus('Could not start servers: $error');
    }
  });

  service.on('stopServers').listen((_) async {
    if (stopping) return;
    await DiagnosticsLogService.record(
      'servers_stop_requested',
      details: {'reason': 'Stop requested by the user.'},
    );
    stopping = true;
    servicesRunning = false;
    await DiagnosticsLogService.markServiceRunning(false);
    diagnosticsTimer?.cancel();
    diagnosticsTimer = null;
    for (final token in downloadTokens) {
      token.cancel('Receiver services stopped by the user.');
    }

    final server = httpServer;
    httpServer = null;
    if (server != null) {
      await server.close(force: true);
    }
    udp?.close();
    udp = null;
    beaconTimer?.cancel();
    beaconTimer = null;

    String? stopError;
    try {
      await ftpServer.stop();
    } catch (error) {
      stopError = 'FTP shutdown failed: $error';
    }
    try {
      await downloadStorageChannel.invokeMethod<void>('releaseWifiLock');
      await DiagnosticsLogService.record('wifi_lock_released');
    } on PlatformException catch (error) {
      stopError ??= 'Could not release Wi-Fi lock: ${error.message}';
      await DiagnosticsLogService.record(
        'wifi_lock_release_failed',
        details: {'error': error.message ?? error.code},
      );
    }
    try {
      await downloadStorageChannel.invokeMethod<void>('setFtpEnabled', {
        'enabled': false,
      });
    } on PlatformException catch (error) {
      stopError = 'Could not save stopped state: ${error.message}';
    }
    try {
      await downloadQueue;
    } on Exception catch (error) {
      stopError ??= 'Could not finish cancelling downloads: $error';
    }
    if (stopError == null) {
      service.invoke('ftpStatus', {
        'text': 'HTTP and FTP servers stopped.',
        'running': false,
        'port': null,
      });
      service.invoke('status', {'text': 'HTTP and FTP servers stopped.'});
    } else {
      service.invoke('ftpStatus', {
        'text': stopError,
        'running': false,
        'port': null,
      });
    }
    await DiagnosticsLogService.record(
      'receiver_service_stopped',
      details: {'reason': 'Stop requested by the user.', 'error': ?stopError},
    );
    await service.stopSelf();
  });

  service.on('getFtpStatus').listen((_) {
    service.invoke('ftpStatus', {
      'text': servicesRunning
          ? 'HTTP and FTP servers running.'
          : ftpServer.isRunning
          ? 'Starting HTTP and FTP servers...'
          : runtimeState.ftpStatusText,
      'running': servicesRunning,
      'port': ftpServer.activePort,
    });
  });

  service.on('setFilesDir').listen((data) {
    final path = data?['path'] as String?;
    if (path != null && path.isNotEmpty) {
      runtimeState.customFilesDir = path;
    }
  });

  service.on('setMoviesDir').listen((data) {
    final path = data?['path'] as String?;
    if (path != null && path.isNotEmpty) {
      runtimeState.moviesDir = path;
    }
  });

  service.on('batteryUpdate').listen((data) {
    final info = BatteryInfo.fromMap(data);
    if (info != null) {
      runtimeState.cachedBattery = info;
    }
  });

  // 1. UDP Broadcast Beacon so New Phone finds Old Phone automatically
  try {
    final wifiLockMode = await downloadStorageChannel.invokeMethod<String>(
      'acquireWifiLock',
    );
    if (wifiLockMode == null || wifiLockMode.isEmpty) {
      throw StateError('Android did not report the active Wi-Fi lock mode.');
    }
    await DiagnosticsLogService.record(
      'wifi_lock_acquired',
      details: {'mode': wifiLockMode},
    );
    await ftpServer.start();
    udp = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
    udp!.broadcastEnabled = true;

    Future<void> sendBeacon() async {
      try {
        final battery = await _readBatteryInfo(runtimeState);
        final payload = utf8.encode(
          jsonEncode({
            'service': 'lan_media_receiver',
            'port': kHttpPort,
            'device': kDeviceName,
            if (battery != null) 'battery': battery.level,
            if (battery != null) 'isCharging': battery.isCharging,
            'isDownloading': runtimeState.isDownloading,
          }),
        );
        final targets = await getBroadcastTargets();
        for (final target in targets) {
          try {
            udp?.send(payload, target, kDiscoveryPort);
          } on SocketException {
            // The socket may close while a beacon is being sent.
          }
        }
      } on SocketException {
        // Network interfaces can be unavailable while Wi-Fi reconnects.
      }
    }

    unawaited(sendBeacon());
    beaconTimer = Timer.periodic(const Duration(seconds: 3), (_) {
      unawaited(sendBeacon());
    });

    httpServer = await HttpServer.bind(
      InternetAddress.anyIPv4,
      kHttpPort,
      shared: true,
    );
    servicesRunning = true;
    runtimeState.updateStatus(service, 'Listening on Wi-Fi port $kHttpPort...');
    service.invoke('ftpStatus', {
      'text': 'HTTP and FTP servers running.',
      'running': true,
      'port': ftpServer.activePort,
    });

    httpServer!.listen((HttpRequest req) async {
      final remoteIp = req.connectionInfo?.remoteAddress;

      // Security Gate 1: Must originate from local Wi-Fi LAN
      if (remoteIp == null || !isPrivateLanIp(remoteIp)) {
        req.response
          ..statusCode = 403
          ..write('Forbidden: LAN only');
        await req.response.close();
        return;
      }

      // Security Gate 2: Must include matching PIN header
      if (req.headers.value('x-auth-token') != kSharedPin) {
        req.response
          ..statusCode = 401
          ..write('Unauthorized: Invalid PIN');
        await req.response.close();
        return;
      }

      if (req.method == 'GET' && req.uri.path == '/ping') {
        final battery = await _readBatteryInfo(runtimeState);
        req.response
          ..statusCode = 200
          ..headers.contentType = ContentType.json
          ..write(
            jsonEncode({
              'ok': true,
              'device': kDeviceName,
              if (battery != null) 'battery': battery.level,
              if (battery != null) 'isCharging': battery.isCharging,
              if (battery != null) 'updatedAtMs': battery.updatedAtMs,
              'status': runtimeState.statusText,
              'isDownloading': runtimeState.isDownloading,
            }),
          );
        await req.response.close();
        return;
      }

      if (req.method == 'GET' && req.uri.path == '/battery') {
        final battery = await _readBatteryInfo(runtimeState);
        req.response
          ..statusCode = 200
          ..headers.contentType = ContentType.json
          ..write(
            jsonEncode({
              'ok': battery != null,
              'device': kDeviceName,
              'battery': battery?.level,
              'isCharging': battery?.isCharging ?? false,
              'updatedAtMs': battery?.updatedAtMs,
            }),
          );
        await req.response.close();
        return;
      }

      if (req.method == 'GET' && req.uri.path == '/status') {
        final battery = await _readBatteryInfo(runtimeState);
        req.response
          ..statusCode = 200
          ..headers.contentType = ContentType.json
          ..write(
            jsonEncode({
              'ok': true,
              'device': kDeviceName,
              'battery': battery?.level,
              'isCharging': battery?.isCharging ?? false,
              'updatedAtMs': battery?.updatedAtMs,
              'status': runtimeState.statusText,
              'isDownloading': runtimeState.isDownloading,
              'activeFile': runtimeState.activeFile,
              'progress': runtimeState.progressPct,
            }),
          );
        await req.response.close();
        return;
      }

      if (req.method == 'POST' && req.uri.path == '/download') {
        late final String url;
        String? customName;

        try {
          final rawBody = await utf8.decoder.bind(req).join();
          final body = jsonDecode(rawBody) as Map<String, dynamic>;
          url = (body['url'] as String? ?? '').trim();
          customName = body['filename'] as String?;
        } catch (_) {
          req.response
            ..statusCode = 400
            ..write('Invalid JSON body');
          await req.response.close();
          return;
        }

        if (!(url.startsWith('http://') || url.startsWith('https://'))) {
          req.response
            ..statusCode = 400
            ..write('Invalid URL');
          await req.response.close();
          return;
        }

        // Acknowledge immediately so New Phone doesn't wait for a 2GB download
        req.response
          ..statusCode = 202
          ..headers.contentType = ContentType.json
          ..write(
            jsonEncode({
              'ok': true,
              'message': 'Download started on old phone',
            }),
          );
        await req.response.close();

        final cancelToken = CancelToken();
        downloadTokens.add(cancelToken);
        downloadQueue = downloadQueue.then((_) async {
          if (!servicesRunning || cancelToken.isCancelled) {
            downloadTokens.remove(cancelToken);
            return;
          }
          try {
            await downloadVideo(
              dio: dio,
              service: service,
              state: runtimeState,
              url: url,
              cancelToken: cancelToken,
              customName: customName,
            );
          } finally {
            downloadTokens.remove(cancelToken);
          }
        });
        return;
      }

      req.response.statusCode = 404;
      await req.response.close();
    });

    await DiagnosticsLogService.record(
      'servers_started',
      details: {
        'httpPort': kHttpPort,
        'ftpPort': ftpServer.activePort,
        'rssBytes': ProcessInfo.currentRss,
      },
    );
    diagnosticsTimer = Timer.periodic(const Duration(minutes: 1), (_) {
      unawaited(DiagnosticsLogService.recordServiceHeartbeat());
      unawaited(
        DiagnosticsLogService.record(
          'receiver_service_heartbeat',
          details: {
            'httpRunning': httpServer != null,
            'ftpRunning': ftpServer.isRunning,
            'ftpPort': ftpServer.activePort,
            'rssBytes': ProcessInfo.currentRss,
            'downloadQueuePending': downloadTokens.length,
          },
        ),
      );
    });
  } catch (error, stackTrace) {
    stopping = true;
    servicesRunning = false;
    diagnosticsTimer?.cancel();
    await DiagnosticsLogService.record(
      'receiver_service_startup_failed',
      details: {'error': error.toString(), 'stackTrace': '$stackTrace'},
    );
    await DiagnosticsLogService.markServiceRunning(false);
    await httpServer?.close(force: true);
    httpServer = null;
    udp?.close();
    udp = null;
    beaconTimer?.cancel();
    beaconTimer = null;
    try {
      await downloadStorageChannel.invokeMethod<void>('releaseWifiLock');
      await DiagnosticsLogService.record('wifi_lock_released');
    } on PlatformException catch (error) {
      await DiagnosticsLogService.record(
        'wifi_lock_release_failed',
        details: {'error': error.message ?? error.code},
      );
    }
    await ftpServer.stop();
    await downloadStorageChannel.invokeMethod<void>('setFtpEnabled', {
      'enabled': false,
    });
    service.invoke('ftpStatus', {
      'text': 'Could not start servers: $error',
      'running': false,
      'port': null,
    });
    await service.stopSelf();
  }
}
