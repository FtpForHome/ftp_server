import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_background_service/flutter_background_service.dart';

import '../app_config.dart';
import '../models/receiver_runtime_state.dart';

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

Future<void> setServiceNotification(
  ServiceInstance service,
  ReceiverRuntimeState state,
  String title,
  String content,
) async {
  if (service is AndroidServiceInstance) {
    try {
      await service.setForegroundNotificationInfo(
        title: title,
        content: '$content\n${state.ftpStatusText}',
      );
    } on Exception catch (error) {
      debugPrint('Could not update the foreground notification: $error');
    }
  }
}

Future<void> downloadVideo({
  required Dio dio,
  required ServiceInstance service,
  required ReceiverRuntimeState state,
  required String url,
  required CancelToken cancelToken,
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
    await downloadStorageChannel.invokeMethod<void>('writeChunk', {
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
    await setServiceNotification(service, state, 'Starting download...', url);

    final useSelectedFolder =
        await downloadStorageChannel.invokeMethod<bool>('hasSelectedFolder') ??
        false;
    Directory? moviesDir;
    if (!useSelectedFolder) {
      final directoryPath =
          state.moviesDir ??
          await downloadStorageChannel.invokeMethod<String>(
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
      cancelToken: cancelToken,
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
      documentWriterId = await downloadStorageChannel.invokeMethod<int>(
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
          await setServiceNotification(
            service,
            state,
            'Downloading ($pct%)',
            fileName,
          );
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
          await setServiceNotification(
            service,
            state,
            'Downloading ($mb MB)',
            fileName,
          );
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
    await setServiceNotification(service, state, 'Saving file...', fileName);

    final writerId = documentWriterId;
    if (writerId != null) {
      await downloadStorageChannel.invokeMethod<void>('finishWriting', {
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
        await downloadStorageChannel.invokeMethod<void>('cancelWriting', {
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
    await setServiceNotification(
      service,
      state,
      'Media Receiver Active',
      'Ready for next link ($fileName)',
    );
  }
}
