import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../app_config.dart';

class DiagnosticsLogService {
  static Future<bool> record(
    String event, {
    Map<String, Object?> details = const {},
  }) async {
    final entry = jsonEncode({
      'timestamp': DateTime.now().toUtc().toIso8601String(),
      'event': event,
      ...details,
    });
    try {
      await downloadStorageChannel.invokeMethod<void>('appendDiagnosticLog', {
        'entry': entry,
      });
      return true;
    } on PlatformException catch (error) {
      debugPrint(
        'Could not persist diagnostic event "$event": ${error.message}',
      );
      return false;
    } on MissingPluginException catch (error) {
      debugPrint('Could not persist diagnostic event "$event": $error');
      return false;
    }
  }

  static Future<String> readLogs() async {
    return await downloadStorageChannel.invokeMethod<String>(
          'getDiagnosticLogs',
        ) ??
        '';
  }

  static Future<void> clearLogs() async {
    await downloadStorageChannel.invokeMethod<void>('clearDiagnosticLogs');
  }

  static Future<Map<String, Object?>> readSystemInfo() async {
    try {
      final info = await downloadStorageChannel
          .invokeMapMethod<dynamic, dynamic>('getDiagnosticSystemInfo');
      return info == null ? {} : Map<String, Object?>.from(info);
    } on PlatformException catch (error) {
      debugPrint('Could not read diagnostic system info: ${error.message}');
      return {};
    } on MissingPluginException catch (error) {
      debugPrint('Could not read diagnostic system info: $error');
      return {};
    }
  }

  static Future<bool> markServiceRunning(bool running) async {
    try {
      await downloadStorageChannel.invokeMethod<void>(
        'setReceiverServiceRunning',
        {'running': running},
      );
      return true;
    } on PlatformException catch (error) {
      debugPrint('Could not update receiver service marker: ${error.message}');
      return false;
    } on MissingPluginException catch (error) {
      debugPrint('Could not update receiver service marker: $error');
      return false;
    }
  }

  static Future<void> recordServiceHeartbeat() async {
    try {
      await downloadStorageChannel.invokeMethod<void>(
        'updateReceiverServiceHeartbeat',
      );
    } on PlatformException catch (error) {
      debugPrint(
        'Could not update receiver service heartbeat: ${error.message}',
      );
    } on MissingPluginException catch (error) {
      debugPrint('Could not update receiver service heartbeat: $error');
    }
  }

  static Future<bool> recordUnexpectedStopIfMarked() async {
    final Map<dynamic, dynamic>? runState;
    try {
      runState = await downloadStorageChannel.invokeMapMethod<dynamic, dynamic>(
        'getReceiverServiceRunState',
      );
    } on PlatformException catch (error) {
      debugPrint('Could not inspect receiver service marker: ${error.message}');
      return false;
    } on MissingPluginException catch (error) {
      debugPrint('Could not inspect receiver service marker: $error');
      return false;
    }
    if (runState?['running'] != true) return false;

    final startedAtMs = runState?['startedAtMs'];
    final heartbeatAtMs = runState?['heartbeatAtMs'];
    Map<dynamic, dynamic>? exitInfo;
    try {
      exitInfo = await downloadStorageChannel.invokeMapMethod<dynamic, dynamic>(
        'getLastProcessExitInfo',
      );
    } on PlatformException catch (error) {
      debugPrint('Could not read Android process exit info: ${error.message}');
    } on MissingPluginException catch (error) {
      debugPrint('Could not read Android process exit info: $error');
    }

    final exitAtMs = exitInfo?['timestampMs'];
    final hasMatchingExit =
        startedAtMs is num && exitAtMs is num && exitAtMs >= startedAtMs;
    final logged = await record(
      'receiver_service_stop_detected',
      details: {
        'startedAtMs': startedAtMs,
        'lastHeartbeatAtMs': heartbeatAtMs,
        'detectedAtMs': DateTime.now().millisecondsSinceEpoch,
        'androidExitReason': hasMatchingExit
            ? exitInfo!['reason']
            : 'No matching Android process-exit record was available.',
        if (hasMatchingExit) 'androidExitDescription': exitInfo!['description'],
        if (hasMatchingExit) 'androidExitTimestampMs': exitAtMs,
      },
    );
    if (logged) await markServiceRunning(false);
    return logged;
  }
}
