import 'package:flutter/services.dart';

// Change this PIN to your own secret code (must match the New Phone app)
const String kSharedPin = '482910';
const int kHttpPort = 8085;
const int kDiscoveryPort = 41234;
const String kDeviceName = 'Old Phone Media Node';

const MethodChannel deviceChannel = MethodChannel(
  'com.example.ftp_server/device',
);
const MethodChannel downloadStorageChannel = MethodChannel(
  'com.example.ftp_server/download_storage',
);
