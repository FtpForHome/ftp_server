import 'package:flutter_background_service/flutter_background_service.dart';

import '../app_config.dart';
import 'battery_info.dart';

class ReceiverRuntimeState {
  String? customFilesDir;
  String? moviesDir;
  BatteryInfo? cachedBattery;
  String statusText = 'Listening on Wi-Fi port $kHttpPort...';
  bool isDownloading = false;
  String? activeFile;
  int? progressPct;
  String ftpStatusText = 'FTP server stopped.';
  int? ftpPort;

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
