import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ftp_server/services/ftp_server.dart';

const _storage = MethodChannel('com.example.ftp_server/download_storage');
const _username = 'soak-user';
const _password = 'soak-password';
const _heartbeatInterval = Duration(seconds: 30);
const _reconnectInterval = Duration(minutes: 10);

final _soakDuration = _parseDuration(Platform.environment['FTP_SOAK_DURATION']);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late FtpServer server;

  setUp(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_storage, (call) async {
          if (call.method == 'getFtpCredentials') {
            return {'username': _username, 'password': _password};
          }
          throw MissingPluginException('Unexpected method: ${call.method}');
        });
    server = FtpServer(storage: _storage, onStatus: (_) {});
    await server.start();
  });

  tearDown(() async {
    await server.stop();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_storage, null);
  });

  test(
    'FTP listener stays available for the configured soak duration',
    () async {
      final duration = _soakDuration!;
      final address = await _privateLanAddress();
      if (address == null) {
        markTestSkipped('No private IPv4 network interface is available.');
      }

      final deadline = DateTime.now().add(duration);
      var checksSinceReconnect = 0;
      var client = await _FtpClient.connect(address!, server.activePort!);

      try {
        while (DateTime.now().isBefore(deadline)) {
          final remaining = deadline.difference(DateTime.now());
          await Future<void>.delayed(
            remaining < _heartbeatInterval ? remaining : _heartbeatInterval,
          );
          if (!DateTime.now().isBefore(deadline)) break;

          expect(server.isRunning, isTrue);
          expect(server.activePort, isNotNull);
          expect(await client.noop(), '200 OK');
          checksSinceReconnect++;

          if (checksSinceReconnect >=
              _reconnectInterval.inSeconds ~/ _heartbeatInterval.inSeconds) {
            await client.close();
            client = await _FtpClient.connect(address, server.activePort!);
            checksSinceReconnect = 0;
          }
        }

        expect(server.isRunning, isTrue);
        expect(server.activePort, isNotNull);
      } finally {
        await client.close();
      }
    },
    skip: _soakDuration == null
        ? 'Set FTP_SOAK_DURATION (for example 1h or 1d) to run this soak test.'
        : false,
    timeout: _soakDuration == null
        ? const Timeout(Duration(seconds: 30))
        : Timeout(_soakDuration! + const Duration(minutes: 1)),
  );
}

Duration? _parseDuration(String? value) {
  if (value == null) return null;
  final match = RegExp(r'^(\d+)(s|m|h|d)$').firstMatch(value);
  if (match == null) {
    throw FormatException(
      'FTP_SOAK_DURATION must be a positive number followed by s, m, h, or d.',
      value,
    );
  }
  final amount = int.parse(match.group(1)!);
  if (amount < 1) {
    throw FormatException('FTP_SOAK_DURATION must be positive.', value);
  }
  switch (match.group(2)) {
    case 's':
      return Duration(seconds: amount);
    case 'm':
      return Duration(minutes: amount);
    case 'h':
      return Duration(hours: amount);
    case 'd':
      return Duration(days: amount);
  }
  throw FormatException('Unsupported FTP_SOAK_DURATION unit.', value);
}

Future<InternetAddress?> _privateLanAddress() async {
  final interfaces = await NetworkInterface.list(
    type: InternetAddressType.IPv4,
    includeLoopback: false,
  );
  for (final interface in interfaces) {
    for (final address in interface.addresses) {
      final bytes = address.rawAddress;
      if (bytes[0] == 10 ||
          (bytes[0] == 172 && bytes[1] >= 16 && bytes[1] <= 31) ||
          (bytes[0] == 192 && bytes[1] == 168)) {
        return address;
      }
    }
  }
  return null;
}

class _FtpClient {
  _FtpClient(this._socket)
    : _replies = StreamIterator<String>(
        _socket
            .cast<List<int>>()
            .transform(utf8.decoder)
            .transform(const LineSplitter()),
      );

  final Socket _socket;
  final StreamIterator<String> _replies;

  static Future<_FtpClient> connect(InternetAddress address, int port) async {
    final client = _FtpClient(await Socket.connect(address, port));
    expect(await client._readReply(), startsWith('220 '));
    expect(await client._command('USER $_username'), '331 Password required');
    expect(await client._command('PASS $_password'), '230 Login successful');
    return client;
  }

  Future<String> noop() => _command('NOOP');

  Future<String> _command(String command) async {
    _socket.write('$command\r\n');
    await _socket.flush();
    return _readReply();
  }

  Future<String> _readReply() async {
    if (!await _replies.moveNext().timeout(const Duration(seconds: 10))) {
      throw StateError('FTP server closed the connection unexpectedly.');
    }
    return _replies.current;
  }

  Future<void> close() async {
    await _replies.cancel();
    _socket.destroy();
  }
}
