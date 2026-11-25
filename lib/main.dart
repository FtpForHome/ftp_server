import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/services.dart';
import 'package:flutter_background_service/flutter_background_service.dart';
import 'package:material_ui/material_ui.dart';

// Change this PIN to your own secret code (must match the New Phone app)
const String kSharedPin = '482910';
const int kHttpPort = 8085;
const int kDiscoveryPort = 41234;
const String kDeviceName = 'Old Phone Media Node';
const MethodChannel _deviceChannel = MethodChannel(
  'com.example.ftp_server/device',
);
const MethodChannel _downloadStorageChannel = MethodChannel(
  'com.example.ftp_server/download_storage',
);

class _BatteryInfo {
  const _BatteryInfo({
    required this.level,
    required this.isCharging,
    required this.updatedAtMs,
  });

  final int level;
  final bool isCharging;
  final int updatedAtMs;

  static _BatteryInfo? fromMap(Map<dynamic, dynamic>? map) {
    if (map == null) return null;
    final rawLevel = map['level'];
    final level = rawLevel is int
        ? rawLevel
        : int.tryParse(rawLevel?.toString() ?? '');
    if (level == null || level < 0 || level > 100) return null;
    final isCharging = map['isCharging'] == true;
    final rawTs = map['updatedAtMs'];
    final updatedAtMs = rawTs is int
        ? rawTs
        : int.tryParse(rawTs?.toString() ?? '') ?? 0;
    return _BatteryInfo(
      level: level,
      isCharging: isCharging,
      updatedAtMs: updatedAtMs,
    );
  }
}

class _ReceiverRuntimeState {
  String? customFilesDir;
  String? moviesDir;
  _BatteryInfo? cachedBattery;
  String statusText = 'Listening on Wi-Fi port $kHttpPort...';
  bool isDownloading = false;
  String? activeFile;
  int? progressPct;

  void updateStatus(
    ServiceInstance service,
    String text, {
    bool? downloading,
    String? file,
    int? progress,
    bool clearFile = false,
  }) {
    statusText = text;
    if (downloading != null) isDownloading = downloading;
    if (clearFile) {
      activeFile = null;
      progressPct = null;
    } else {
      if (file != null) activeFile = file;
      if (progress != null) progressPct = progress;
    }
    service.invoke('status', {'text': text});
  }
}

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

Future<_BatteryInfo?> _readBatteryInfo(_ReceiverRuntimeState state) async {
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

  _BatteryInfo? fileBattery;
  for (final path in candidates.toSet()) {
    try {
      final file = File(path);
      if (!await file.exists()) continue;
      final raw = await file.readAsString();
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic>) {
        final parsed = _BatteryInfo.fromMap(decoded);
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

Future<List<InternetAddress>> _getBroadcastTargets() async {
  final targets = <String, InternetAddress>{
    '255.255.255.255': InternetAddress('255.255.255.255'),
  };
  try {
    final interfaces = await NetworkInterface.list(
      type: InternetAddressType.IPv4,
      includeLoopback: false,
    );
    for (final iface in interfaces) {
      for (final addr in iface.addresses) {
        if (!_isPrivateLanIp(addr)) continue;
        final p = addr.rawAddress;
        final directed = '${p[0]}.${p[1]}.${p[2]}.255';
        targets[directed] = InternetAddress(directed);
      }
    }
  } catch (_) {}
  return targets.values.toList();
}

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await initReceiverService();
  runApp(const MaterialApp(home: ReceiverHomePage()));
}

Future<void> initReceiverService() async {
  final service = FlutterBackgroundService();
  await service.configure(
    androidConfiguration: AndroidConfiguration(
      onStart: onReceiverStart,
      autoStart: true,
      isForegroundMode: true,
      foregroundServiceTypes: [AndroidForegroundType.dataSync],
      initialNotificationTitle: 'Media Receiver Active',
      initialNotificationContent: 'Waiting for download links on Wi-Fi...',
    ),
    iosConfiguration: IosConfiguration(autoStart: false),
  );
}

bool _isPrivateLanIp(InternetAddress addr) {
  final p = addr.rawAddress;
  if (p.length != 4) return false;
  if (p[0] == 10) return true; // 10.0.0.0/8
  if (p[0] == 192 && p[1] == 168) return true; // 192.168.0.0/16
  if (p[0] == 172 && p[1] >= 16 && p[1] <= 31) return true; // 172.16.0.0/12
  return false;
}

String _sanitizeFilename(String raw, {String defaultExt = '.mp4'}) {
  var cleaned = raw.replaceAll(RegExp(r'[\\/:*?"<>|\x00-\x1F]'), '_').trim();
  while (cleaned.startsWith('.')) {
    cleaned = cleaned.substring(1).trim();
  }
  if (cleaned.isEmpty || cleaned == '.' || cleaned == '..') {
    return 'video_${DateTime.now().millisecondsSinceEpoch}$defaultExt';
  }

  final dotIdx = cleaned.lastIndexOf('.');
  String base;
  String ext;
  if (dotIdx > 0 && dotIdx < cleaned.length - 1) {
    base = cleaned.substring(0, dotIdx);
    ext = cleaned.substring(dotIdx);
  } else {
    base = cleaned.replaceAll('.', '');
    ext = defaultExt;
  }

  if (ext.length > 16) {
    ext = defaultExt;
  }
  if (base.isEmpty) {
    base = 'video_${DateTime.now().millisecondsSinceEpoch}';
  }

  // Keep room for ".part" suffix well under Android's 255-byte filename limit.
  const maxBaseLength = 180;
  if (base.length > maxBaseLength) {
    base = base.substring(0, maxBaseLength);
  }
  return '$base$ext';
}

String _resolveFilename(String url, Headers headers, String? customName) {
  final ct = (headers.value(Headers.contentTypeHeader) ?? '').toLowerCase();
  final defaultExt = ct.contains('matroska') || ct.contains('mkv')
      ? '.mkv'
      : '.mp4';

  if (customName != null && customName.trim().isNotEmpty) {
    return _sanitizeFilename(customName, defaultExt: defaultExt);
  }

  final cd = headers.value('content-disposition');
  if (cd != null) {
    final extMatch = RegExp(
      r"filename\*\s*=\s*(?:UTF-8''|utf-8'')?([^;\n]+)",
      caseSensitive: false,
    ).firstMatch(cd);
    if (extMatch != null) {
      final raw = extMatch.group(1)!.trim().replaceAll('"', '');
      try {
        return _sanitizeFilename(
          Uri.decodeComponent(raw),
          defaultExt: defaultExt,
        );
      } catch (_) {
        return _sanitizeFilename(raw, defaultExt: defaultExt);
      }
    }

    final m = RegExp(
      r'filename\s*=\s*"?([^";\n]+)"?',
      caseSensitive: false,
    ).firstMatch(cd);
    if (m != null) {
      return _sanitizeFilename(m.group(1)!, defaultExt: defaultExt);
    }
  }

  final uri = Uri.tryParse(url);
  final last = (uri != null && uri.pathSegments.isNotEmpty)
      ? uri.pathSegments.last
      : '';
  if (last.isNotEmpty) {
    try {
      return _sanitizeFilename(
        Uri.decodeComponent(last),
        defaultExt: defaultExt,
      );
    } catch (_) {
      return _sanitizeFilename(last, defaultExt: defaultExt);
    }
  }

  return _sanitizeFilename('', defaultExt: defaultExt);
}

Future<void> _setNotification(
  ServiceInstance service,
  String title,
  String content,
) async {
  if (service is AndroidServiceInstance) {
    try {
      await service.setForegroundNotificationInfo(
        title: title,
        content: content,
      );
    } catch (_) {}
  }
}

Future<void> _downloadVideo({
  required Dio dio,
  required ServiceInstance service,
  required _ReceiverRuntimeState state,
  required String url,
  String? customName,
}) async {
  RandomAccessFile? raf;
  File? partFile;
  File? finalFile;
  int? documentWriterId;
  final safChunkBuffer = BytesBuilder(copy: false);
  var safBufferedBytes = 0;
  String fileName = 'video_${DateTime.now().millisecondsSinceEpoch}.mp4';

  Future<void> flushSafBuffer() async {
    final writerId = documentWriterId;
    if (writerId == null || safBufferedBytes == 0) return;
    final bytes = safChunkBuffer.takeBytes();
    safBufferedBytes = 0;
    await _downloadStorageChannel.invokeMethod<void>('writeChunk', {
      'writerId': writerId,
      'bytes': bytes,
    });
  }

  try {
    state.updateStatus(
      service,
      'Connecting: $url',
      downloading: true,
      file: fileName,
      progress: 0,
    );
    await _setNotification(service, 'Starting download...', url);

    final useSelectedFolder =
        await _downloadStorageChannel.invokeMethod<bool>('hasSelectedFolder') ??
        false;
    Directory? moviesDir;
    if (!useSelectedFolder) {
      final directoryPath =
          state.moviesDir ??
          await _downloadStorageChannel.invokeMethod<String>(
            'getDefaultDirectory',
          );
      if (directoryPath == null || directoryPath.isEmpty) {
        throw StateError('The download directory is unavailable.');
      }
      moviesDir = Directory(directoryPath);
      if (!await moviesDir.exists()) {
        await moviesDir.create(recursive: true);
      }
    }

    final resp = await dio.get<ResponseBody>(
      url,
      options: Options(
        responseType: ResponseType.stream,
        headers: const {'accept-encoding': 'identity'},
      ),
    );

    final bodyStream = resp.data?.stream;
    if (bodyStream == null) {
      throw Exception('Empty response stream');
    }

    fileName = _resolveFilename(url, resp.headers, customName);
    state.updateStatus(
      service,
      'Downloading (0%): $fileName',
      downloading: true,
      file: fileName,
      progress: 0,
    );
    if (useSelectedFolder) {
      documentWriterId = await _downloadStorageChannel.invokeMethod<int>(
        'startWriting',
        {'fileName': fileName},
      );
      if (documentWriterId == null) {
        throw StateError('Could not open a file in the selected folder.');
      }
    } else {
      final outputDirectory = moviesDir;
      if (outputDirectory == null) {
        throw StateError('The download directory is unavailable.');
      }
      finalFile = File('${outputDirectory.path}/$fileName');
      partFile = File('${finalFile.path}.part');
      if (await partFile.exists()) {
        await partFile.delete();
      }

      // Open the file before streaming so path and permission errors surface
      // immediately rather than after a long download.
      raf = await partFile.open(mode: FileMode.write);
    }

    final contentEncoding =
        (resp.headers.value(Headers.contentEncodingHeader) ?? '').toLowerCase();
    final isCompressed =
        contentEncoding == 'gzip' ||
        contentEncoding == 'deflate' ||
        contentEncoding == 'compress';
    final total = isCompressed
        ? -1
        : (int.tryParse(
                resp.headers.value(Headers.contentLengthHeader) ?? '',
              ) ??
              -1);

    int received = 0;
    int lastPct = -1;
    DateTime lastNotifyAt = DateTime.fromMillisecondsSinceEpoch(0);

    await for (final chunk in bodyStream) {
      if (chunk.isNotEmpty) {
        final writerId = documentWriterId;
        if (writerId != null) {
          safChunkBuffer.add(chunk);
          safBufferedBytes += chunk.length;
          if (safBufferedBytes >= 256 * 1024) {
            await flushSafBuffer();
          }
        } else {
          // Awaiting writeFrom provides backpressure so slow flash storage
          // never falls behind network reads or queues gigabytes in RAM.
          await raf!.writeFrom(chunk);
        }
        received += chunk.length;
      }

      if (total > 0) {
        final pct = ((received / total) * 100).clamp(0, 99).floor();
        final now = DateTime.now();
        if (pct != lastPct &&
            (pct % 5 == 0 ||
                now.difference(lastNotifyAt) >= const Duration(seconds: 1))) {
          lastPct = pct;
          lastNotifyAt = now;
          state.updateStatus(
            service,
            'Downloading ($pct%): $fileName',
            downloading: true,
            file: fileName,
            progress: pct,
          );
          await _setNotification(service, 'Downloading ($pct%)', fileName);
        }
      } else {
        final now = DateTime.now();
        if (now.difference(lastNotifyAt) >= const Duration(seconds: 1)) {
          lastNotifyAt = now;
          final mb = (received / (1024 * 1024)).toStringAsFixed(1);
          state.updateStatus(
            service,
            'Downloading ($mb MB): $fileName',
            downloading: true,
            file: fileName,
          );
          await _setNotification(service, 'Downloading ($mb MB)', fileName);
        }
      }
    }

    await flushSafBuffer();
    state.updateStatus(
      service,
      'Finalizing: $fileName',
      downloading: true,
      file: fileName,
      progress: 99,
    );
    await _setNotification(service, 'Saving file...', fileName);

    final writerId = documentWriterId;
    if (writerId != null) {
      await _downloadStorageChannel.invokeMethod<void>('finishWriting', {
        'writerId': writerId,
      });
      documentWriterId = null;
    } else {
      final outputFile = finalFile;
      final temporaryFile = partFile;
      final outputHandle = raf;
      if (outputFile == null || temporaryFile == null || outputHandle == null) {
        throw StateError('The download output file is unavailable.');
      }
      await outputHandle.flush();
      await outputHandle.close();
      raf = null;

      if (await outputFile.exists()) {
        await outputFile.delete();
      }
      await temporaryFile.rename(outputFile.path);
      partFile = null;
    }

    state.updateStatus(
      service,
      'Completed: $fileName',
      downloading: false,
      file: fileName,
      progress: 100,
    );
  } catch (e) {
    final writerId = documentWriterId;
    if (writerId != null) {
      try {
        await _downloadStorageChannel.invokeMethod<void>('cancelWriting', {
          'writerId': writerId,
        });
      } catch (_) {}
    }
    try {
      await raf?.close();
    } catch (_) {}
    try {
      if (partFile != null && await partFile.exists()) {
        await partFile.delete();
      }
    } catch (_) {}
    state.updateStatus(
      service,
      'Failed ($fileName): $e',
      downloading: false,
      clearFile: true,
    );
  } finally {
    await _setNotification(
      service,
      'Media Receiver Active',
      'Ready for next link ($fileName)',
    );
  }
}

@pragma('vm:entry-point')
void onReceiverStart(ServiceInstance service) async {
  final dio = Dio(
    BaseOptions(
      connectTimeout: const Duration(seconds: 20),
      receiveTimeout: const Duration(seconds: 90),
      followRedirects: true,
    ),
  );
  final runtimeState = _ReceiverRuntimeState();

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
    final info = _BatteryInfo.fromMap(data);
    if (info != null) {
      runtimeState.cachedBattery = info;
    }
  });

  // 1. UDP Broadcast Beacon so New Phone finds Old Phone automatically
  final udp = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
  udp.broadcastEnabled = true;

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
      final targets = await _getBroadcastTargets();
      for (final target in targets) {
        try {
          udp.send(payload, target, kDiscoveryPort);
        } catch (_) {}
      }
    } catch (_) {}
  }

  unawaited(sendBeacon());
  Timer.periodic(const Duration(seconds: 3), (_) => sendBeacon());

  // Serialize downloads so concurrent requests never clobber notification
  // state or collide on temporary .part files.
  Future<void> downloadQueue = Future<void>.value();

  // 2. Local HTTP Endpoint for Download Triggers
  final server = await HttpServer.bind(
    InternetAddress.anyIPv4,
    kHttpPort,
    shared: true,
  );
  server.listen((HttpRequest req) async {
    final remoteIp = req.connectionInfo?.remoteAddress;

    // Security Gate 1: Must originate from local Wi-Fi LAN
    if (remoteIp == null || !_isPrivateLanIp(remoteIp)) {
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
          jsonEncode({'ok': true, 'message': 'Download started on old phone'}),
        );
      await req.response.close();

      downloadQueue = downloadQueue.then(
        (_) => _downloadVideo(
          dio: dio,
          service: service,
          state: runtimeState,
          url: url,
          customName: customName,
        ),
      );
      return;
    }

    req.response.statusCode = 404;
    await req.response.close();
  });
}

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
  String _lastEvent = 'Listening on Wi-Fi port $kHttpPort...';
  String? _downloadDirectory;
  bool _isChoosingDirectory = false;
  StreamSubscription<Map<String, dynamic>?>? _statusSub;
  Timer? _batteryTimer;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _statusSub = FlutterBackgroundService().on('status').listen((data) {
      if (mounted) setState(() => _lastEvent = '${data?['text'] ?? ''}');
    });
    _syncDeviceContext();
    _batteryTimer = Timer.periodic(
      const Duration(seconds: 10),
      (_) => _refreshBatteryInfo(),
    );
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _statusSub?.cancel();
    _batteryTimer?.cancel();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _syncDeviceContext();
    }
  }

  Future<void> _syncDeviceContext() async {
    try {
      final filesDir = await _deviceChannel.invokeMethod<String>('getFilesDir');
      if (filesDir != null && filesDir.isNotEmpty) {
        FlutterBackgroundService().invoke('setFilesDir', {'path': filesDir});
      }
    } catch (_) {}
    try {
      final downloadDirectory = await _deviceChannel.invokeMethod<String>(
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

  Future<void> _selectDownloadDirectory() async {
    setState(() => _isChoosingDirectory = true);
    try {
      final path = await _deviceChannel.invokeMethod<String>(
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
      final raw = await _deviceChannel.invokeMethod<Map<dynamic, dynamic>>(
        'getBatteryInfo',
      );
      final parsed = _BatteryInfo.fromMap(raw);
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
    return Scaffold(
      appBar: AppBar(title: const Text('Old Phone Receiver')),
      body: Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              const _ReceiverLogo(),
              const SizedBox(height: 16),
              const Text(
                'Receiver Running in Background',
                style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
              ),
              const SizedBox(height: 8),
              Text(
                'Saves to: ${downloadDirectory == null ? 'Loading folder...' : _displayDownloadDirectory(downloadDirectory)}\nPIN: $kSharedPin',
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
              const SizedBox(height: 20),
              Text(
                _lastEvent,
                textAlign: TextAlign.center,
                style: const TextStyle(color: Colors.blueGrey),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
