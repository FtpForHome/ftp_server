import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';

typedef FtpStatusCallback = void Function(String message);

class FtpServer {
  FtpServer({required this._storage, required this._onStatus});

  static const int primaryControlPort = 2121;
  static const int alternateControlPort = 2122;
  static const int passivePortStart = 50000;
  static const int passivePortEnd = 50020;
  static const List<int> _controlPorts = [
    primaryControlPort,
    alternateControlPort,
  ];
  static const int _maxClients = 4;

  final MethodChannel _storage;
  final FtpStatusCallback _onStatus;
  final Set<_FtpSession> _sessions = {};
  ServerSocket? _server;
  int? _port;
  String? _username;
  String? _password;

  bool get isRunning => _server != null;
  int? get activePort => _port;

  Future<void> start() async {
    if (isRunning) {
      _onStatus('FTP server running on port $_port.');
      return;
    }

    final credentials = await _storage.invokeMapMethod<String, String>(
      'getFtpCredentials',
    );
    final username = credentials?['username'];
    final password = credentials?['password'];
    if (username == null ||
        username.isEmpty ||
        password == null ||
        password.isEmpty) {
      throw StateError('FTP credentials are unavailable.');
    }

    Object? lastError;
    for (final port in _controlPorts) {
      try {
        final server = await ServerSocket.bind(
          InternetAddress.anyIPv4,
          port,
          shared: false,
        );
        _server = server;
        _port = port;
        _username = username;
        _password = password;
        server.listen(
          _acceptClient,
          onError: (Object error, StackTrace stackTrace) {
            _onStatus('FTP listener error: $error');
          },
          onDone: () {
            if (!identical(_server, server)) return;
            _server = null;
            _port = null;
            _username = null;
            _password = null;
            _onStatus('FTP listener closed unexpectedly.');
          },
        );
        _onStatus('FTP server running on port $port.');
        return;
      } on SocketException catch (error) {
        lastError = error;
      }
    }
    throw StateError('Could not bind FTP ports 2121 or 2122: $lastError');
  }

  Future<void> stop() async {
    final server = _server;
    if (server == null) {
      _onStatus('FTP server stopped.');
      return;
    }
    _server = null;
    _port = null;
    _username = null;
    _password = null;
    await server.close();
    final sessions = _sessions.toList();
    for (final session in sessions) {
      await session.close();
    }
    _onStatus('FTP server stopped.');
  }

  void _acceptClient(Socket socket) {
    if (_sessions.length >= _maxClients ||
        !_isPrivateLanAddress(socket.remoteAddress)) {
      socket.destroy();
      return;
    }

    final session = _FtpSession(
      socket: socket,
      storage: _storage,
      username: _username!,
      password: _password!,
      onClosed: (closedSession) => _sessions.remove(closedSession),
    );
    _sessions.add(session);
    unawaited(session.run());
  }
}

class _FtpSession {
  _FtpSession({
    required this.socket,
    required this.storage,
    required this.username,
    required this.password,
    required this.onClosed,
  });

  final Socket socket;
  final MethodChannel storage;
  final String username;
  final String password;
  final void Function(_FtpSession) onClosed;

  ServerSocket? _passiveServer;
  String _currentPath = '';
  String? _pendingUsername;
  String? _renameFrom;
  int _restartOffset = 0;
  bool _authenticated = false;
  bool _closed = false;
  Timer? _authenticationTimer;

  Future<void> run() async {
    _authenticationTimer = Timer(
      const Duration(seconds: 60),
      () => unawaited(close()),
    );
    try {
      await _reply('220 Media FTP service ready');
      await for (final rawLine
          in socket
              .cast<List<int>>()
              .transform(utf8.decoder)
              .transform(const LineSplitter())) {
        if (rawLine.length > 4096) {
          await _reply('500 Command line too long');
          continue;
        }
        final line = rawLine.trimRight();
        final separator = line.indexOf(' ');
        final command = (separator < 0 ? line : line.substring(0, separator))
            .toUpperCase();
        final argument = separator < 0
            ? ''
            : line.substring(separator + 1).trimLeft();
        if (command.isEmpty) continue;

        try {
          final shouldClose = await _handleCommand(command, argument);
          if (shouldClose) break;
        } on PlatformException catch (error) {
          await _reply('550 ${_singleLine(error.message ?? error.code)}');
        } on StateError catch (error) {
          await _reply('550 ${_singleLine(error.message)}');
        } on IOException catch (error) {
          await _reply('550 ${_singleLine(error.toString())}');
        } on FormatException {
          await _reply('501 Invalid command argument');
        }
      }
    } on SocketException {
      // The client closed its connection.
    } on FormatException {
      await _tryReply('500 Invalid command encoding');
    } finally {
      await close();
    }
  }

  Future<bool> _handleCommand(String command, String argument) async {
    switch (command) {
      case 'QUIT':
        await _reply('221 Goodbye');
        return true;
      case 'USER':
        _pendingUsername = argument;
        _authenticated = false;
        await _reply('331 Password required');
        return false;
      case 'PASS':
        if (_pendingUsername == null ||
            !_constantTimeEquals(_pendingUsername!, username) ||
            !_constantTimeEquals(argument, password)) {
          await _reply('530 Login incorrect');
          return false;
        }
        _authenticated = true;
        _authenticationTimer?.cancel();
        _authenticationTimer = null;
        await _reply('230 Login successful');
        return false;
      case 'SYST':
        await _reply('215 UNIX Type: L8');
        return false;
      case 'FEAT':
        await _reply('211-Features');
        await _reply(' UTF8');
        await _reply('211 End');
        return false;
      case 'OPTS':
        await _reply(
          argument.toUpperCase() == 'UTF8 ON'
              ? '200 UTF8 enabled'
              : '501 Unsupported option',
        );
        return false;
      case 'NOOP':
        await _reply('200 OK');
        return false;
      case 'TYPE':
        await _reply('200 Type set');
        return false;
      case 'MODE':
        await _reply(
          argument.toUpperCase() == 'S'
              ? '200 Mode set to stream'
              : '504 Only stream mode is supported',
        );
        return false;
      case 'STRU':
        await _reply(
          argument.toUpperCase() == 'F'
              ? '200 Structure set to file'
              : '504 Only file structure is supported',
        );
        return false;
      case 'AUTH':
        await _reply('504 TLS is not supported');
        return false;
      case 'PBSZ':
      case 'PROT':
        await _reply('503 TLS is not supported');
        return false;
      case 'PORT':
      case 'EPRT':
        await _reply('502 Active data connections are disabled');
        return false;
    }

    if (!_authenticated) {
      await _reply('530 Please login with USER and PASS');
      return false;
    }

    switch (command) {
      case 'PWD':
      case 'XPWD':
        final path = _currentPath.isEmpty ? '/' : '/$_currentPath';
        await _reply(
          '257 "${path.replaceAll('"', '""')}" is current directory',
        );
      case 'CWD':
      case 'XCWD':
        final path = _resolvePath(argument.isEmpty ? '/' : argument);
        final item = await _stat(path);
        if (item['isDirectory'] != true) {
          await _reply('550 Not a directory');
          return false;
        }
        _currentPath = path;
        await _reply('250 Directory changed');
      case 'CDUP':
      case 'XCUP':
        if (_currentPath.isNotEmpty) {
          final separator = _currentPath.lastIndexOf('/');
          _currentPath = separator < 0
              ? ''
              : _currentPath.substring(0, separator);
        }
        await _reply('250 Directory changed');
      case 'PASV':
        await _startPassive();
      case 'EPSV':
        await _startExtendedPassive();
      case 'LIST':
      case 'NLST':
        await _list(argument, namesOnly: command == 'NLST');
      case 'RETR':
        await _retrieve(argument);
      case 'STOR':
        await _store(argument, append: false);
      case 'APPE':
        await _store(argument, append: true);
      case 'SIZE':
        final item = await _stat(_resolvePath(argument));
        if (item['isDirectory'] == true) {
          await _reply('550 Not a file');
        } else {
          await _reply('213 ${_asInt(item['size'])}');
        }
      case 'MDTM':
        final item = await _stat(_resolvePath(argument));
        final modified = DateTime.fromMillisecondsSinceEpoch(
          _asInt(item['lastModified']),
          isUtc: true,
        );
        await _reply('213 ${_formatTimestamp(modified)}');
      case 'DELE':
        await storage.invokeMethod<void>('delete', {
          'path': _resolvePath(argument),
        });
        await _reply('250 File deleted');
      case 'MKD':
      case 'XMKD':
        final path = _resolvePath(argument);
        await storage.invokeMethod<void>('makeDirectory', {'path': path});
        await _reply('257 "/$path" created');
      case 'RMD':
      case 'XRMD':
        await storage.invokeMethod<void>('removeDirectory', {
          'path': _resolvePath(argument),
        });
        await _reply('250 Directory removed');
      case 'RNFR':
        final path = _resolvePath(argument);
        await _stat(path);
        _renameFrom = path;
        await _reply('350 Send RNTO to complete rename');
      case 'RNTO':
        final source = _renameFrom;
        if (source == null) {
          await _reply('503 Send RNFR first');
          return false;
        }
        _renameFrom = null;
        await storage.invokeMethod<void>('rename', {
          'source': source,
          'destination': _resolvePath(argument),
        });
        await _reply('250 Rename successful');
      case 'REST':
        final offset = int.parse(argument);
        if (offset < 0) {
          await _reply('501 Invalid restart offset');
        } else {
          _restartOffset = offset;
          await _reply('350 Restart position accepted');
        }
      case 'ABOR':
        await _closePassive();
        await _reply('226 Abort successful');
      case 'HELP':
        await _reply('214 FTP commands available; AUTH TLS is not supported');
      default:
        await _reply('502 Command not implemented');
    }
    return false;
  }

  Future<void> _startPassive() async {
    await _closePassive();
    ServerSocket? listener;
    Object? lastError;
    for (
      var port = FtpServer.passivePortStart;
      port <= FtpServer.passivePortEnd;
      port++
    ) {
      try {
        listener = await ServerSocket.bind(
          InternetAddress.anyIPv4,
          port,
          shared: false,
        );
        break;
      } on SocketException catch (error) {
        lastError = error;
      }
    }
    if (listener == null) {
      throw StateError('Could not open an FTP data port: $lastError');
    }
    _passiveServer = listener;
    final address = await _advertisedAddress();
    final octets = address.rawAddress;
    final port = listener.port;
    await _reply(
      '227 Entering Passive Mode '
      '(${octets[0]},${octets[1]},${octets[2]},${octets[3]},'
      '${port >> 8},${port & 255})',
    );
  }

  Future<void> _startExtendedPassive() async {
    await _closePassive();
    ServerSocket? listener;
    Object? lastError;
    for (
      var port = FtpServer.passivePortStart;
      port <= FtpServer.passivePortEnd;
      port++
    ) {
      try {
        listener = await ServerSocket.bind(
          InternetAddress.anyIPv4,
          port,
          shared: false,
        );
        break;
      } on SocketException catch (error) {
        lastError = error;
      }
    }
    if (listener == null) {
      throw StateError('Could not open an FTP data port: $lastError');
    }
    _passiveServer = listener;
    await _reply('229 Entering Extended Passive Mode (|||${listener.port}|)');
  }

  Future<InternetAddress> _advertisedAddress() async {
    final peer = socket.remoteAddress;
    final interfaces = await NetworkInterface.list(
      type: InternetAddressType.IPv4,
      includeLoopback: false,
    );
    final candidates = <InternetAddress>[];
    for (final interface in interfaces) {
      for (final address in interface.addresses) {
        if (_isPrivateLanAddress(address)) candidates.add(address);
      }
    }
    for (final address in candidates) {
      if (_sameSubnet(address, peer)) return address;
    }
    if (candidates.isNotEmpty) return candidates.first;
    throw StateError('No private IPv4 address is available for FTP.');
  }

  Future<Socket> _acceptDataConnection() async {
    final listener = _passiveServer;
    _passiveServer = null;
    if (listener == null) {
      throw StateError('Use PASV or EPSV before transferring data.');
    }
    try {
      final dataSocket = await listener
          .timeout(const Duration(seconds: 30))
          .first;
      if (!_sameAddress(dataSocket.remoteAddress, socket.remoteAddress) ||
          !_isPrivateLanAddress(dataSocket.remoteAddress)) {
        dataSocket.destroy();
        throw StateError(
          'FTP data connection must come from the control client.',
        );
      }
      return dataSocket;
    } on TimeoutException {
      throw StateError('Timed out waiting for the FTP data connection.');
    } finally {
      await listener.close();
    }
  }

  Future<void> _list(String argument, {required bool namesOnly}) async {
    final path = _resolvePath(_listingPath(argument));
    final items = await _listDirectory(path);
    final listener = _passiveServer;
    if (listener == null) {
      throw StateError('Use PASV or EPSV before requesting a directory list.');
    }
    await _reply('150 Opening data connection for directory listing');
    final data = await _acceptDataConnection();
    try {
      for (final item in items) {
        final name = _singleLine(item['name']?.toString() ?? '');
        if (namesOnly) {
          data.write('$name\r\n');
        } else {
          final directory = item['isDirectory'] == true;
          final size = _asInt(item['size']);
          final modified = DateTime.fromMillisecondsSinceEpoch(
            _asInt(item['lastModified']),
          );
          final mode = directory ? 'drwxr-xr-x' : '-rw-r--r--';
          data.write(
            '$mode 1 ftp ftp $size ${_formatListDate(modified)} $name\r\n',
          );
        }
      }
      await data.flush();
    } finally {
      await data.close();
    }
    await _reply('226 Directory transfer complete');
  }

  Future<void> _retrieve(String argument) async {
    final path = _resolvePath(argument);
    final item = await _stat(path);
    if (item['isDirectory'] == true) {
      throw StateError('Cannot retrieve a folder.');
    }
    final readerId = await storage.invokeMethod<int>('startReading', {
      'path': path,
      'offset': _restartOffset,
    });
    if (readerId == null) throw StateError('Could not open the FTP file.');
    _restartOffset = 0;
    if (_passiveServer == null) {
      await storage.invokeMethod<void>('closeReading', {'readerId': readerId});
      throw StateError('Use PASV or EPSV before retrieving a file.');
    }

    Socket? data;
    try {
      await _reply('150 Opening binary data connection');
      data = await _acceptDataConnection();
      while (true) {
        final chunk = await storage.invokeMethod<Uint8List>('readChunk', {
          'readerId': readerId,
          'maxBytes': 64 * 1024,
        });
        if (chunk == null || chunk.isEmpty) break;
        data.add(chunk);
      }
      await data.flush();
      await data.close();
      data = null;
      await _reply('226 Transfer complete');
    } finally {
      data?.destroy();
      await storage.invokeMethod<void>('closeReading', {'readerId': readerId});
    }
  }

  Future<void> _store(String argument, {required bool append}) async {
    final path = _resolvePath(argument);
    final writerId = await storage.invokeMethod<int>('startWriting', {
      'path': path,
      'append': append,
      'offset': _restartOffset,
    });
    if (writerId == null) throw StateError('Could not create the FTP file.');
    _restartOffset = 0;
    if (_passiveServer == null) {
      await storage.invokeMethod<void>('cancelWriting', {'writerId': writerId});
      throw StateError('Use PASV or EPSV before storing a file.');
    }

    Socket? data;
    var finished = false;
    try {
      await _reply('150 Opening binary data connection');
      data = await _acceptDataConnection();
      await for (final chunk in data) {
        await storage.invokeMethod<void>('writeChunk', {
          'writerId': writerId,
          'bytes': chunk,
        });
      }
      await storage.invokeMethod<void>('finishWriting', {'writerId': writerId});
      finished = true;
      await _reply('226 Transfer complete');
    } finally {
      data?.destroy();
      if (!finished) {
        await storage.invokeMethod<void>('cancelWriting', {
          'writerId': writerId,
        });
      }
    }
  }

  Future<Map<dynamic, dynamic>> _stat(String path) async {
    final result = await storage.invokeMapMethod<dynamic, dynamic>('stat', {
      'path': path,
    });
    if (result == null) throw StateError('FTP item does not exist.');
    return result;
  }

  Future<List<Map<dynamic, dynamic>>> _listDirectory(String path) async {
    final result = await storage.invokeListMethod<dynamic>('listDirectory', {
      'path': path,
    });
    if (result == null) throw StateError('Could not list the FTP folder.');
    return result.whereType<Map<dynamic, dynamic>>().toList();
  }

  String _resolvePath(String argument) {
    if (argument.codeUnits.any((unit) => unit < 0x20 || unit == 0x7f) ||
        argument.contains('\\')) {
      throw const FormatException('Invalid FTP path');
    }
    final parts = <String>[];
    if (!argument.startsWith('/')) parts.addAll(_currentPath.split('/'));
    for (final part in argument.split('/')) {
      if (part.isEmpty || part == '.') continue;
      if (part == '..') {
        if (parts.isNotEmpty) parts.removeLast();
      } else {
        parts.add(part);
      }
    }
    return parts.join('/');
  }

  String _listingPath(String argument) {
    final trimmed = argument.trim();
    if (trimmed.isEmpty ||
        trimmed == '-a' ||
        trimmed == '-l' ||
        trimmed == '-la') {
      return '';
    }
    if (trimmed.startsWith('-')) {
      final separator = trimmed.indexOf(' ');
      return separator < 0 ? '' : trimmed.substring(separator + 1).trimLeft();
    }
    return trimmed;
  }

  Future<void> _closePassive() async {
    final listener = _passiveServer;
    _passiveServer = null;
    if (listener != null) await listener.close();
  }

  Future<void> _reply(String message) async {
    if (_closed) return;
    socket.write('$message\r\n');
    await socket.flush();
  }

  Future<void> _tryReply(String message) async {
    try {
      await _reply(message);
    } on SocketException {
      // The connection is already gone.
    }
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _authenticationTimer?.cancel();
    _authenticationTimer = null;
    await _closePassive();
    socket.destroy();
    onClosed(this);
  }
}

bool _isPrivateLanAddress(InternetAddress address) {
  if (address.type != InternetAddressType.IPv4) return false;
  final bytes = address.rawAddress;
  return bytes[0] == 10 ||
      (bytes[0] == 192 && bytes[1] == 168) ||
      (bytes[0] == 172 && bytes[1] >= 16 && bytes[1] <= 31);
}

bool _sameAddress(InternetAddress first, InternetAddress second) =>
    first.type == second.type && first.address == second.address;

bool _sameSubnet(InternetAddress first, InternetAddress second) {
  if (first.type != InternetAddressType.IPv4 ||
      second.type != InternetAddressType.IPv4) {
    return false;
  }
  final a = first.rawAddress;
  final b = second.rawAddress;
  return a[0] == b[0] && a[1] == b[1] && a[2] == b[2];
}

bool _constantTimeEquals(String first, String second) {
  final a = utf8.encode(first);
  final b = utf8.encode(second);
  var difference = a.length ^ b.length;
  final length = a.length > b.length ? a.length : b.length;
  for (var i = 0; i < length; i++) {
    difference |= (i < a.length ? a[i] : 0) ^ (i < b.length ? b[i] : 0);
  }
  return difference == 0;
}

int _asInt(Object? value) => value is num ? value.toInt() : 0;

String _singleLine(String value) =>
    value.replaceAll(RegExp(r'[\r\n\x00-\x1f\x7f]'), ' ');

String _formatTimestamp(DateTime dateTime) {
  String two(int value) => value.toString().padLeft(2, '0');
  return '${dateTime.year}${two(dateTime.month)}${two(dateTime.day)}'
      '${two(dateTime.hour)}${two(dateTime.minute)}${two(dateTime.second)}';
}

String _formatListDate(DateTime dateTime) {
  const months = [
    'Jan',
    'Feb',
    'Mar',
    'Apr',
    'May',
    'Jun',
    'Jul',
    'Aug',
    'Sep',
    'Oct',
    'Nov',
    'Dec',
  ];
  final now = DateTime.now();
  if (now.difference(dateTime).inDays > 180) {
    return '${months[dateTime.month - 1]} ${dateTime.day.toString().padLeft(2, '0')}  ${dateTime.year}';
  }
  return '${months[dateTime.month - 1]} ${dateTime.day.toString().padLeft(2, '0')} '
      '${dateTime.hour.toString().padLeft(2, '0')}:${dateTime.minute.toString().padLeft(2, '0')}';
}
