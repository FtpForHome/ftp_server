import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ftp_server/services/diagnostics_log_service.dart';

const _channel = MethodChannel('com.example.ftp_server/download_storage');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Map<String, Object?> runState;
  late Map<String, Object?>? processExitInfo;
  late List<Map<String, dynamic>> entries;

  setUp(() {
    runState = {'running': true, 'startedAtMs': 1000, 'heartbeatAtMs': 2000};
    processExitInfo = {
      'timestampMs': 3000,
      'reason': 'low_memory',
      'description': 'Process killed due to low memory.',
    };
    entries = [];

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, (call) async {
          switch (call.method) {
            case 'getReceiverServiceRunState':
              return runState;
            case 'getLastProcessExitInfo':
              return processExitInfo;
            case 'appendDiagnosticLog':
              entries.add(
                jsonDecode(call.arguments['entry'] as String)
                    as Map<String, dynamic>,
              );
              return null;
            case 'setReceiverServiceRunning':
              runState['running'] = call.arguments['running'] as bool;
              return null;
            default:
              throw MissingPluginException('Unexpected method: ${call.method}');
          }
        });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, null);
  });

  test('records Android exit reason and clears stale service marker', () async {
    expect(await DiagnosticsLogService.recordUnexpectedStopIfMarked(), isTrue);

    expect(entries, hasLength(1));
    expect(entries.single['event'], 'receiver_service_stop_detected');
    expect(entries.single['androidExitReason'], 'low_memory');
    expect(entries.single['lastHeartbeatAtMs'], 2000);
    expect(runState['running'], isFalse);
  });

  test('does not record a stop when the service marker is clear', () async {
    runState['running'] = false;

    expect(await DiagnosticsLogService.recordUnexpectedStopIfMarked(), isFalse);
    expect(entries, isEmpty);
  });

  test('does not attribute an older Android exit to the current run', () async {
    processExitInfo = {
      'timestampMs': 900,
      'reason': 'low_memory',
      'description': 'An earlier process exit.',
    };

    expect(await DiagnosticsLogService.recordUnexpectedStopIfMarked(), isTrue);
    expect(
      entries.single['androidExitReason'],
      'No matching Android process-exit record was available.',
    );
    expect(entries.single.containsKey('androidExitDescription'), isFalse);
  });
}
